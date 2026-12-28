import Foundation

/// A task interruption can also cancel queued work or stop a shell. A member
/// request sends at most one Escape. The two purposes never fall back to each other.
enum GroupMemberInterrupt {
    enum Action: String, Codable, Sendable {
        case interrupt, dismissStatus

        func accepts(_ screen: String, agent: AgentKind, conversation: UUID) -> Bool {
            switch self {
            case .interrupt: return GroupMemberInterrupt.ready(screen, agent: agent)
            case .dismissStatus:
                guard agent == .codex, let page = CodexStatusIdentity.modalPage(screen) else { return false }
                if case .session(let visible) = page { return visible == conversation }
                return true
            }
        }
    }

    static func ready(_ screen: String, agent: AgentKind) -> Bool {
        let tail = ActivityDetector.nonemptyTail(screen).suffix(8)
        guard !tail.contains(where: { $0.contains("```") }),
              !RemoteMessageReadiness.hasMenu(screen, agent: agent) else { return false }
        func hint(_ pattern: String) -> Bool {
            tail.contains { $0.range(of: pattern, options: .regularExpression) != nil }
        }
        switch agent {
        case .codex:
            guard CodexStatusIdentity.modalPage(screen) == nil, CodexGoalScreen.workingReady(screen),
                  let composer = tail.lastIndex(where: { $0.hasPrefix("›") || $0.hasPrefix("»") }) else { return false }
            // Escape can move a queued follow-up into the composer. Never
            // combine that transition with Terminal's implicit Return.
            let compact = tail.joined().lowercased().filter { !$0.isWhitespace }
            guard !compact.contains("queuedfollow-up"), !compact.contains("editlastqueued"),
                  !compact.contains("tabtoqueue"),
                  let hint = tail[..<composer].last(where: { !$0.allSatisfy { "─━╌ ".contains($0) } }),
                  hint.range(of: #"(?i)^(?:[•◦\x{2800}-\x{28ff}]\s+|Working\b)[^()]*\([^()]*\besc to interrupt\b[^()]*\)\s*$"#, options: .regularExpression) != nil else { return false }
            // Validate all lines below the spinner. A blank first line can
            // conceal a multiline draft. Allow the status bar's Working state.
            let composerAndFooter = tail[composer...].joined(separator: "\n")
                .replacingOccurrences(of: " · Working · ", with: " · Ready · ")
            return CodexProgressScreen.ready(composerAndFooter)
        case .claude:
            return ClaudeComposerReadiness.emptyInterruptComposer(screen) &&
                hint(#"(?i)\besc(?:ape)? to (?:interrupt|stop)\b"#)
        case .agy:
            return AgyComposerReadiness.isEmpty(screen) &&
                hint(#"(?i)\besc(?:ape)? to (?:interrupt|stop|cancel)\b"#)
        case .shell: return false
        }
    }

    struct Receipt: Codable {
        let request: UUID
        let group: UUID
        let leader: UUID
        let member: UUID
        let conversation: UUID
        var action: Action? // Older receipts were all response interrupts.
        var sent = false

        func reply(repeated: Bool) -> JSONObject {
            ["requestID": request.uuidString, "groupID": group.uuidString, "memberID": member.uuidString,
             "targetConversationID": conversation.uuidString.lowercased(), "alreadyRequested": repeated,
             "escapeSent": sent, "stage": sent ? (action == .dismissStatus ? "statusCloseRequested" : "interruptRequested") : "unconfirmed"]
        }
    }
}

extension ApprovalEngine {
    // Reserve before dispatch, including across restarts. An unknown delivery
    // must never cause a retry to interrupt the next turn of the same thread.
    private func memberInterrupts() throws -> [GroupMemberInterrupt.Receipt] {
        guard let json = store.value("sessionGroupMemberInterrupts") else { return [] }
        return try JSONDecoder().decode([GroupMemberInterrupt.Receipt].self, from: Data(json.utf8))
    }

    private func saveMemberInterrupt(_ entry: GroupMemberInterrupt.Receipt, remove: Bool = false) throws {
        var entries = try memberInterrupts()
        entries.removeAll { $0.request == entry.request }
        if !remove { entries.append(entry) }
        let data = try JSONEncoder().encode(entries.suffix(128))
        try store.set("sessionGroupMemberInterrupts", String(decoding: data, as: UTF8.self))
    }

    func interruptGroupMember(_ object: JSONObject) async throws -> JSONObject {
        guard let groupID = try GroupWaitRequest.uuid(object, "groupID"),
              let memberID = try GroupWaitRequest.uuid(object, "memberID") else {
            throw RemoteHTTPError(400, "그룹 ID와 중단할 구성원 ID를 지정해주세요.")
        }
        let expected = try GroupWaitRequest.uuid(object, "expectedConversationID")
        let action: GroupMemberInterrupt.Action = try GroupWaitRequest.flag(object, "dismissStatusOnly") ? .dismissStatus : .interrupt
        let request = try GroupWaitRequest.uuid(object, "requestID") ?? UUID()
        let (group, leader, member, live) = try await groupLeaderEvidence(object, groupID: groupID, memberID: memberID, workerControl: true)
        guard group.canDirect(leader.id, worker: memberID) else {
            throw RemoteHTTPError(403, "그룹장 본인만 직속 구성원의 대화를 중단할 수 있습니다.")
        }
        guard let live, live.id != object["sessionID"] as? String, !live.providerIdentityAmbiguous, let thread = UUID(uuidString: member.conversationID),
              live.conversationID.flatMap(UUID.init(uuidString:)) == thread, expected == nil || expected == thread,
              member.runtimeID == nil || member.runtimeID == live.id else { throw GroupJobProvider.stale() }
        let session = live.session, id = live.id
        func previous() throws -> JSONObject? {
            guard let receipt = try memberInterrupts().first(where: { $0.request == request }) else { return nil }
            guard receipt.group == groupID, receipt.member == memberID, receipt.leader == leader.id,
                      receipt.conversation == thread, (receipt.action ?? .interrupt) == action else {
                    throw RemoteHTTPError(409, "다른 대화 또는 동작에서 사용한 요청 ID입니다.")
                }
            return receipt.reply(repeated: true)
        }
        if let reply = try previous() { return reply }
        if action == .dismissStatus {
            guard session.agent == .codex, session.terminal == .terminal, screenAdapters[.terminal]?.backgroundStatusInput != nil else {
                throw RemoteHTTPError(409, "Terminal의 원래 Codex 탭에서만 Session status를 닫을 수 있습니다.")
            }
        }
        guard groupWorkerActions.insert(id).inserted else { throw RemoteHTTPError(409, "구성원의 기존 요청이 진행 중입니다.") }
        defer { groupWorkerActions.remove(id) }

        func validate() throws {
            try Task.checkCancellation()
            guard !snapshot.paused, !remoteInputStopped, !clearingMessageGroups.contains(groupID), !groupClearActive(groupID),
                  pendingClear(groupID: groupID, memberID: memberID, runtime: id) == nil,
                  !sendingMessages.contains(id), !groupStatusQueries.contains(id), !automaticInputBusy(id),
                  !settingSessionPolicy(id), !codexAccountInputHeld(id), !changingGoals.contains(id), codexProgressJobs[id] == nil,
                  let now = sessions[id], now.pid == session.pid, now.started == session.started, now.tty == session.tty,
                  now.agent == session.agent, now.terminal == session.terminal, now.cwd == session.cwd,
                  ![.ended, .approval, .input].contains(now.phase), !now.pendingInTerminal,
                  now.agent != .agy || now.phase == .working, currentJobEndpoint(live, group: group, member: member) else {
                throw RemoteHTTPError(409, "그룹이나 입력 상태가 바뀌었거나 다른 작업이 터미널을 사용 중입니다.")
            }
            if now.agent == .codex {
                let sources = [now.codexApprovalBinding?.threadID, questionThreadBySession[id],
                               groupConversationStarts[id]?.id, groupStatusIdentities[id]?.conversationID]
                guard !sources.compactMap({ $0.flatMap(UUID.init(uuidString:)) }).contains(where: { $0 != thread }),
                      invalidatedGroupConversationIDs[id]?.contains(thread) != true,
                      groupConversationStarts[id].map({ $0.id != nil || $0.since == .distantPast }) ?? true else {
                    throw GroupJobProvider.stale()
                }
            }
        }
        try validate()
        guard !(await userInputHasPriority(id, backgroundOnly: true)) else {
            throw RemoteHTTPError(409, "해당 탭에서 입력 중입니다. 입력이 끝난 뒤 다시 확인해주세요.")
        }
        let (_, confirmedLeader, _, confirmed) = try await groupLeaderEvidence(object, groupID: groupID, memberID: memberID, workerControl: true)
        guard confirmedLeader.id == leader.id, let confirmed, !confirmed.providerIdentityAmbiguous,
              confirmed.id == id, confirmed.conversationID == live.conversationID, confirmed.providerHome == live.providerHome else {
            throw GroupJobProvider.stale()
        }
        let frame = try await remoteTerminal(sessionID: id, realtime: true, textOnly: true, requireFresh: true)
        guard frame.inputReason == nil, frame.outputReason == nil, frame.question == nil,
              action.accepts(frame.screen, agent: session.agent, conversation: thread), !(await userInputHasPriority(id, backgroundOnly: true)) else {
            if action == .dismissStatus { throw RemoteHTTPError(409, "대상 대화의 Session status를 확인하지 못해 Esc를 보내지 않았습니다.") }
            throw RemoteHTTPError(409, "실행 중인 응답과 빈 입력창, Esc 중단 안내를 함께 확인할 수 없어 중단하지 않았습니다.")
        }
        try validate()
        if let reply = try previous() { return reply }
        var input: JSONObject = ["sessionID": id, "revision": frame.revision, "kind": "escape"]
        if usesOrcaSnapshot(session), let stream = frame.streamID { input["relay"] = true; input["streamID"] = stream }
        var receipt = GroupMemberInterrupt.Receipt(request: request, group: groupID, leader: leader.id, member: memberID, conversation: thread, action: action)
        try saveMemberInterrupt(receipt)
        do {
            _ = try await remoteInput(input, automaticAuthorization: { try validate() },
                                      authorizationSource: action == .dismissStatus ? "그룹장 상태 창 닫기" : "그룹장 대화 중단",
                                      backgroundOnly: true, memberInterrupt: action)
        } catch {
            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" {
                try saveMemberInterrupt(receipt, remove: true)
            }
            throw error
        }
        receipt.sent = true
        try saveMemberInterrupt(receipt)
        return receipt.reply(repeated: false)
    }
}
