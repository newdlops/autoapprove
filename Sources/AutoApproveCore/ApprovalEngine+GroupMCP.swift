import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    private func observeGroupMCPIdentity(_ object: JSONObject, owner: String) {
        guard object["agentKind"] as? String == AgentKind.codex.rawValue,
              object["codexCallerSource"] as? String == "codex_mcp_metadata",
              let id = (object["codexCallerConversationID"] as? String).flatMap(UUID.init(uuidString:)),
              (object["conversationID"] as? String).flatMap(UUID.init(uuidString:)) == id,
              let runtime = object["codexCallerRuntimeID"] as? String, let session = sessions[runtime],
              session.agent == .codex, session.phase != .ended,
              let home = object["codexCallerHome"] as? String, home.hasPrefix("/"),
              !home.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        let now = groupMCPClock()
        groupMCPIdentities = groupMCPIdentities.filter { now - $0.value.observedAt < Self.groupMCPIdentityLifetime }
        guard groupMCPIdentities[owner] != nil || groupMCPIdentities.count < 1024 else { return }
        if invalidatedGroupConversationIDs[runtime]?.contains(id) == true { return }
        if let receipt = groupStatusIdentities[runtime], receipt.matches(session, home: home), receipt.contradictedRollout == id { return }
        if let issued = groupClearOperations?.reversed().lazy.flatMap(\.targets).first(where: {
            $0.identifies(session) && $0.providerHome == home
        }), issued.phase == "issued" || (issued.phase == "needs_review" && issued.issuedAt != nil && issued.afterID == nil),
           let before = UUID(uuidString: issued.beforeID) {
            guard id != before else { return }
            groupMCPIdentities = groupMCPIdentities.filter {
                $0.value.runtimeID != runtime || $0.value.conversationID != before
            }
        }
        let previous = groupMCPIdentities[owner]
        // The same helper can see multiple conversations. Retain the conflict
        // until it expires or the bound terminal starts a new conversation.
        let conflict = previous.map { $0.pid == session.pid && $0.started == session.started && $0.runtimeID == runtime && $0.tty == session.tty && $0.cwd == session.cwd &&
            $0.home == home && $0.conversationID != id } == true
        let observedAt = conflict ? previous?.observedAt ?? now : now
        groupMCPIdentities[owner] = GroupMCPIdentity(pid: session.pid, started: session.started, runtimeID: runtime, tty: session.tty, cwd: session.cwd,
                                                    home: home, conversationID: conflict ? nil : id, observedAt: observedAt, receivedAt: Date())
        if groupStatusIdentities[runtime]?.fromMCP == true, groupMCPIdentity(for: session, home: home) == nil,
           groupStatusIdentities[runtime]?.home == home {
            groupStatusIdentities.removeValue(forKey: runtime)
        }
    }

    func groupMCPIdentity(for session: AgentSession, home: String?) -> GroupMCPIdentity? {
        let now = groupMCPClock()
        let candidates = groupMCPIdentities.values.filter {
            $0.runtimeID == session.id && $0.pid == session.pid && $0.started == session.started && $0.tty == session.tty && $0.cwd == session.cwd &&
                (home == nil || $0.home == home) && now - $0.observedAt < Self.groupMCPIdentityLifetime
        }
        guard let match = candidates.first, let id = match.conversationID,
              candidates.allSatisfy({ $0.home == match.home && $0.conversationID == id }) else { return nil }
        return match
    }

    func discardGroupMCPIdentities(for runtime: String) {
        groupMCPIdentities = groupMCPIdentities.filter { $0.value.runtimeID != runtime }
    }

    public func terminalProfileGroups(candidates:[TerminalProfileCandidate]) throws -> [TerminalProfileGroup] {
        TerminalProfileGroup.capture(try SessionGroupStore(directory:paths.directory).load(),candidates:candidates)
    }

    public func restoreTerminalProfileGroups(_ profile:TerminalSessionProfile,results:[TerminalProfileRestoreResult],
                                            previous:[TerminalProfileCandidate]) async throws {
        let profile = try profile.validated().applyingRestoredDirectories(results)
        let store = SessionGroupStore(directory:paths.directory), saved = try store.load()
        let savedSnapshots=profile.groups ?? TerminalProfileGroup.capture(saved,candidates:profile.entries.map {.init(id:$0.id.uuidString,entry:$0)})
        let snapshots = try TerminalProfileGroupRestore.resolveMemberIDs(savedSnapshots, in: saved)
        let successful=results.filter {$0.phase == .opened || $0.phase == .alreadyOpen}
        guard !snapshots.isEmpty, !successful.isEmpty else { return }
        var next=try TerminalProfileGroupRestore.merge(snapshots,into:saved,restored:Set(successful.map(\.id)))
        var pending:[TerminalProfileGroupAttachment]=[]
        for snapshot in snapshots {
            guard let gi=next.firstIndex(where:{$0.id==snapshot.group.id}) else{continue}
            for link in snapshot.links {
                guard let result=successful.first(where:{$0.id==link.entryID}),let entry=profile.entries.first(where:{$0.id==link.entryID}),
                      let mi=next[gi].members.firstIndex(where:{$0.id==link.memberID}) else{continue}
                let active=previous.filter {$0.entry.key==entry.key}
                if result.phase == .alreadyOpen,active.count==1,let original=active.first,
                   let current=sessions[original.id],current.phase != .ended,current.agent.rawValue==entry.agent,current.cwd==entry.cwd {
                    if next[gi].members[mi].runtimeID != current.id { next[gi].members[mi].tabShell = nil }
                    next[gi].members[mi].runtimeID=current.id
                } else if let tty=result.tty,TerminalProfileLauncher.validTTY(tty) {
                    pending.append(.init(groupID:snapshot.group.id,memberID:link.memberID,entry:entry,tty:tty,
                                         excludedRuntimes:Set(previous.map(\.id)),expires:Date().addingTimeInterval(120)))
                }
            }
        }
        if next != saved {try store.save(next,expected:saved)}
        for attachment in pending {
            profileGroupAttachments.removeAll {$0.groupID==attachment.groupID && $0.memberID==attachment.memberID}
            profileGroupAttachments.append(attachment)
        }
        if !pending.isEmpty { _ = try await sessionGroupSessions() }
        refreshSessionGroupBadges()
    }

    /// A recovery receipt is not a CLI question. The caller must still prove an
    /// empty composer from a fresh screen before sending exactly /status.
    func codexGroupStatusEligible(_ session: AgentSession) -> Bool {
        guard session.agent == .codex, ![.ended, .approval].contains(session.phase) else { return false }
        if session.pendingInTerminal {
            return session.pendingRequestID?.hasPrefix("capacity:review:") == true
        }
        return true // Work can continue while /status reads the current session.
    }

    private func groupStatusBlockReason(_ session: AgentSession,includeNativeInput:Bool = true) -> (message: String, transient: Bool)? {
        let id = session.id
        if !codexGroupStatusEligible(session) { return ("터미널의 질문·승인 상태를 먼저 확인해주세요.", false) }
        if snapshot.paused || remoteInputStopped { return ("AutoApprove가 일시정지되어 세션 ID 조회를 보류했습니다.", false) }
        if codexAccountInputHeld(id) { return (codexApprovalHoldReason(sessionID: id) ?? Self.codexAccountHoldMessage, false) }
        if changingGoals.contains(id) { return ("이 세션의 Goal 설정을 변경하고 있어 ID 조회를 보류했습니다.", false) }
        if automaticInputBusy(id) { return ("자동 승인 또는 복구 입력을 전달하고 있어 ID 조회를 보류했습니다. 입력 완료 후 다시 갱신해주세요.", true) }
        if remoteInputSessions.contains(id) { return ("원래 터미널에서 입력을 전달하는 중이라 ID 조회를 기다립니다.", true) }
        if remoteUserInputHasPriority(id) { return ("최근 터미널 입력의 보호 시간이 끝나기를 기다립니다.", true) }
        if includeNativeInput && nativeUserInputHasPriority(id) { return ("터미널 앱의 키보드·원격 조작 우선권이 유지되어 ID 조회를 보류했습니다. 입력과 보조키를 놓은 뒤 다시 갱신해주세요.", true) }
        return nil
    }
    private func groupStatusBlockReason(_ session:AgentSession,backgroundOnly:Bool) async -> (message:String,transient:Bool)? {
        guard backgroundOnly else {return groupStatusBlockReason(session)}
        if let reason=groupStatusBlockReason(session,includeNativeInput:false) {return reason}
        if await nativeUserInputHasPriority(session.id,backgroundOnly:true) {return ("대상 터미널의 키보드·원격 조작 우선권이 유지되어 ID 조회를 보류했습니다.",true)}
        return nil
    }

    /// Explicit queries may wait for a short input cooldown, but never bypass it.
    /// A new question, draft or process replacement is checked again at dispatch.
    func waitForGroupStatusInput(_ original: AgentSession,backgroundOnly:Bool = false) async throws {
        let deadline = Date().addingTimeInterval(3)
        while true {
            try Task.checkCancellation()
            guard let current = sessions[original.id], current.pid == original.pid, current.started == original.started,
                  current.tty == original.tty, current.cwd == original.cwd, current.terminal == original.terminal,
                  current.phase != .ended else { throw AppError.message("원래 터미널 연결이 바뀌어 ID 조회를 보류했습니다.") }
            guard let reason = await groupStatusBlockReason(current,backgroundOnly:backgroundOnly) else { return }
            guard reason.transient, Date() < deadline else { throw AppError.message(reason.message) }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Read the original tab without selecting it. A shared server can own every
    /// rollout in a folder, so its home or a running thread alone cannot bind a tab.
    func groupNamedConversation(_ original: AgentSession, checkResumeTitle: Bool = false) async -> (id: String, home: String, name: String)? {
        guard original.agent == .codex, let host = ScreenHost(kind: original.terminal),
              [.terminal, .iterm].contains(host), remoteCanRead(original),
              let adapter = screenAdapters[host] else { return nil }
        let target = ScreenTarget(tty: original.tty, handle: original.screenHandle,
                                  sourcePID: original.pid, sourceStarted: original.started)
        func readFrame() async -> TerminalScreen? {
            try? await adapter.isolatedRead(host) {
                let snapshot = try (adapter.identityScreens ?? adapter.screens)([target])
                guard snapshot.failures.isEmpty, snapshot.screens.count == 1,
                      snapshot.screens[0].tty == target.tty else { return nil as TerminalScreen? }
                return snapshot.screens[0]
            }
        }
        guard let first = await readFrame(), let title = CodexGroupNamedConversation.title(in: first, cwd: original.cwd),
              let name = CodexProfileConversationBinding.terminalName(title, cwd: original.cwd),
              var server = try? await questionTransport.queueHome(original) else { return nil }
        let home = server.home
        let record = records.first { $0.key == original.id && $0.agent == .codex }
        let arguments = processArgumentsReader
        guard let id = await Task.detached(priority: .utility, operation: { () -> String? in
            let resumed = checkResumeTitle ? record.flatMap(arguments).flatMap(SessionRestartCommand.codexResumeID(arguments:)) : nil
            return CodexGroupNamedConversation.lookup(title: title, cwd: original.cwd, home: home, resumed: resumed) {
                try CodexSubagentApprovals.loadedThreadIDs(CodexQueueConnection(home: home))
            }
        }).value else { return nil }
        server.threadID = id
        guard CodexGroupNamedConversation.compatible(first, id: id), (try? await codexQueue.validate(server, original.cwd)) != nil,
              let last = await readFrame(), CodexGroupNamedConversation.compatible(last, id: id),
              let lastTitle = CodexGroupNamedConversation.title(in: last, cwd: original.cwd),
              CodexProfileConversationBinding.terminalName(lastTitle, cwd: original.cwd) == name else { return nil }
        return (id, home, name)
    }

    public func restoreGroupLeader(_ group: SessionGroup, leaderID: UUID, childID: UUID, target: SessionGroupLiveSession) async throws {
        let live = try await readSessionGroupSessions(reconcile: false, useStatusCache: false)
        let store = SessionGroupStore(directory: paths.directory)
        var groups = try store.load()
        guard !groupClearActive(group.id), let gi = groups.firstIndex(where: { $0.id == group.id }), groups[gi] == group,
              let child = group.members.first(where: { $0.id == childID }),
              let fresh = SessionGroupMatching.match(child, in: live), fresh.id == target.id,
              fresh.conversationID == target.conversationID, fresh.providerHome == target.providerHome,
              fresh.tabShell == target.tabShell else { throw AppError.message("선택한 그룹 또는 터미널이 바뀌었습니다. 다시 확인해주세요.") }
        let ids = Set([leaderID, childID])
        let tasks = try groupOrchestration().assignments
        guard !tasks.contains(where: { $0.groupID == group.id && ($0.status == .working || $0.status == .completed) &&
            (ids.contains($0.workerMemberID) || ids.contains($0.parentMemberID)) }) else {
            throw AppError.message("관련 작업 또는 보고 전달이 끝난 뒤 그룹장 연결을 복구해주세요.")
        }
        let mailbox = try groupMailbox()
        let inbox = try mailbox.inboxOperations(groupID: group.id)[childID]
        guard (inbox?.unacknowledgedCount ?? 0) == 0,
              try !mailbox.visibleWaits(group.id).contains(where: { $0.request.member == childID && $0.state == "waiting" }) else {
            throw AppError.message("하위 구성원의 미수신 메시지와 대기 요청을 처리한 뒤 복구해주세요.")
        }
        let before = groups
        groups[gi] = try SessionGroupMatching.restoringLeader(leaderID, from: childID, in: group, target: fresh)
        try store.save(groups, expected: before)
        refreshSessionGroupBadges()
    }

    @discardableResult public func refreshSessionGroupMemberID(groupID: UUID, memberID: UUID, expectedGroup: SessionGroup? = nil, expectedMember: SessionGroupMember? = nil, selectedReplacement: String? = nil, expectedConversationID: String? = nil, expectedRuntimeID: String? = nil, remainingLeaderOnly: Bool = false, requireIdleIdentityProbe: Bool = false, allowStatusCommand: Bool = true) async throws -> SessionGroupIdentityRefresh {
        let store = SessionGroupStore(directory: paths.directory), saved = try store.load()
        if let expectedGroup, saved.first(where: { $0.id == groupID })?.sameMembership(as: expectedGroup) != true {
            throw RemoteHTTPError(409, "그룹 구성이 바뀌어 갱신하지 않았습니다. get_session_groups로 다시 확인해주세요.")
        }
        guard let group = saved.first(where: { $0.id == groupID }),
              let member = group.members.first(where: { $0.id == memberID }) else {
            throw AppError.message("갱신할 그룹 구성원을 찾지 못했습니다.")
        }
        func checkClear(_ runtime: String?) throws {
            if (expectedGroup != nil || selectedReplacement != nil) && groupClearActive(groupID) {
                throw AppError.message("이 그룹의 초기화가 끝난 뒤 연결을 변경해주세요.")
            }
            if let pending = pendingClear(groupID: groupID, memberID: memberID, runtime: runtime) {
                throw AppError.message(pending.phase == "issued" ? "이 구성원의 초기화 후 새 세션 ID를 확인 중입니다." : "이 구성원은 초기화 대기 중입니다.")
            }
        }
        try checkClear(member.runtimeID)
        if var expectedMember {
            if expectedMember.tabShell == nil { expectedMember.tabShell = member.tabShell }
            if selectedReplacement == nil, expectedConversationID == nil, expectedRuntimeID == nil,
               expectedMember.runtimeID != nil, expectedMember.runtimeID == member.runtimeID {
                expectedMember.conversationID = member.conversationID
                expectedMember.cwd = member.cwd
            }
            guard expectedMember == member else { throw AppError.message("전체 갱신 도중 구성원 연결이 변경되어 이 항목을 보류했습니다.") }
        }
        let isCodex = member.agent == .codex
        let observed = try await readSessionGroupSessions(reconcile: false, useStatusCache: false)
        var connection = SessionGroupMatching.connection(member, in: observed)
        var replacing = false
        if connection == nil {
            connection = SessionGroupMatching.replacement(member, in: observed, selected: selectedReplacement)
            replacing = connection != nil
        }
        if let connection, !SessionGroupMatching.permitsIdentityRefresh(member, candidate: connection,
                conversation: connection.conversationID.flatMap(UUID.init(uuidString:)), live: observed) {
            throw AppError.message("원래 탭과 대화 ID가 서로 다른 실행 세션을 가리켜 갱신을 보류했습니다.")
        }
        if let selectedReplacement, !replacing && (connection?.id != selectedReplacement || connection.map { SessionGroupMatching.ownsTerminal(member, $0) } != true) { throw AppError.message("기존 연결 또는 선택한 대화가 바뀌었습니다. 목록을 다시 확인해주세요.") }
        guard let connection, let original = sessions[connection.id] else {
            throw AppError.message("원래 터미널 연결을 확인해주세요. 다시 실행한 세션은 실행 중인 세션에 연결한 뒤 갱신할 수 있습니다.")
        }
        let runtime = original.id
        try checkClear(runtime)
        let receipt = latestMemberClear(groupID: groupID, memberID: memberID).flatMap { entry in
            !replacing && entry.target.identifies(original) &&
                entry.target.providerHome == connection.providerHome ? entry : nil
        }
        let review = receipt?.target.phase == "needs_review" ? receipt : nil
        let confirmedClear = receipt?.target.phase == "completed" &&
            receipt?.target.afterID.flatMap(UUID.init(uuidString:)) == UUID(uuidString: member.conversationID)
        let superseded = (review != nil || confirmedClear ? receipt.flatMap { UUID(uuidString: $0.target.beforeID) } : nil) ??
            groupStatusIdentities[runtime]?.contradictedRollout
        let oldRollout = superseded != nil && connection.conversationID.flatMap(UUID.init(uuidString:)) == superseded
        let needsStatus = isCodex && review != nil && review?.target.processVerifiedBefore != true && !connection.codexIdentityFromMCP
        guard expectedRuntimeID == nil || expectedRuntimeID == runtime else { throw AppError.message("호출한 그룹장 탭이 바뀌었습니다.") }
        let id: String
        var verifiedInTab = false
        var namedHome: String?
        var verifiedName: String?
        if !oldRollout, !needsStatus, let confirmed = connection.conversationID, UUID(uuidString: confirmed) != nil {
            id = confirmed
        } else if isCodex, !replacing, review == nil, !oldRollout, let named = await groupNamedConversation(original, checkResumeTitle: true) {
            id = named.id
            namedHome = named.home
            verifiedName = named.name
            verifiedInTab = true
        } else {
            if original.agent == .agy { throw AppError.message("agy에서 대화를 시작하거나 재개한 뒤 ID를 다시 갱신해주세요.") }
            guard !isCodex || allowStatusCommand else {
                throw AppError.message("원래 탭의 대화 ID가 확인되면 자동으로 다시 시도합니다.")
            }
            if !isCodex && (original.phase != .idle || original.pendingInTerminal || automaticInputBusy(runtime) || userInputHasPriority(runtime)) {
                throw AppError.message("원래 터미널이 대기 중일 때 갱신할 수 있습니다. 작업·질문·승인 상태를 확인해주세요.")
            }
            id = try await statusConversationID(original, backgroundOnly: isCodex, markRepeatedCard: isCodex, requireIdle: requireIdleIdentityProbe)
            verifiedInTab = true
        }
        let verify = remoteProcessVerifier
        guard try await Task.detached(priority: .utility, operation: { try verify(original) }).value,
              let current = sessions[runtime], current.pid == original.pid, current.started == original.started,
              current.tty == original.tty, current.cwd == original.cwd, current.terminal == original.terminal,
              current.phase != .ended, !remoteInputStopped else {
            throw AppError.message("조회 중 원래 터미널 연결이 바뀌었습니다. 기존 ID를 유지합니다.")
        }
        if connection.codexIdentityFromMCP, groupMCPIdentity(for: current, home: connection.providerHome)?.conversationID != UUID(uuidString: id) {
            throw AppError.message("조회 중 대상 터미널의 MCP 호출 정보가 바뀌었습니다. 세션 ID를 다시 갱신해주세요.")
        }
        guard let uuid = UUID(uuidString: id) else { throw AppError.message("올바른 세션 ID를 확인하지 못했습니다.") }
        let home = namedHome ?? connection.providerHome ?? member.providerHome
        let all = try await readSessionGroupSessions(reconcile: false, useStatusCache: false)
        guard !isRetiredCodexConversation(runtime, id: uuid),
              namedHome == nil || connection.providerHome == nil || namedHome == connection.providerHome,
              let checked = all.first(where: { $0.id == runtime }), checked.session.tty == original.tty,
              checked.session.cwd == original.cwd, checked.workingDirectory == connection.workingDirectory,
              checked.providerHome == connection.providerHome,
              checked.conversationID.map({ UUID(uuidString: $0) == uuid || (verifiedInTab && UUID(uuidString: $0) == superseded) }) ?? verifiedInTab,
              connection.tabShell.map({ $0.identifies(checked.tabShell) }) ?? true,
              SessionGroupMatching.permitsIdentityRefresh(member, candidate: checked, conversation: uuid, live: all) else {
            throw AppError.message("조회 중 원래 탭 또는 대화 ID가 바뀌었거나 다른 세션과 겹쳐 갱신을 보류했습니다.")
        }
        if let expectedConversationID, UUID(uuidString: expectedConversationID) != uuid {
            throw AppError.message("선택한 뒤 대상 대화가 바뀌었습니다. 다시 선택해주세요.")
        }
        if replacing {
            if remainingLeaderOnly {
                let groups = try store.load()
                guard let currentGroup = groups.first(where: { $0.id == groupID }), currentGroup.sameMembership(as: group),
                      let candidate = SessionGroupMatching.remainingLeaderCandidate(memberID, group: currentGroup, groups: groups, live: all),
                      candidate.id == runtime, candidate.conversationID.flatMap(UUID.init(uuidString:)) == uuid else {
                    throw AppError.message("다른 세션의 연결이 바뀌어 그룹장 복구를 보류했습니다. 전체 세션 ID를 다시 갱신해주세요.")
                }
            }
            guard selectedReplacement != nil || !group.members.contains(where: { $0.id != memberID && $0.runtimeID != runtime && $0.tabShell?.identifies(connection.tabShell) == true }),
                  let checked = SessionGroupMatching.replacement(member, in: all, selected: selectedReplacement),
                  checked.id == runtime, checked.tabShell == connection.tabShell, checked.providerHome == home,
                  checked.conversationID.map({UUID(uuidString: $0) == uuid}) ?? true,
                  !all.contains(where: { $0.id != runtime && $0.session.agent == member.agent && $0.providerHome == home && $0.conversationID.flatMap(UUID.init(uuidString:)) == uuid }) else {
                throw AppError.message("교체할 터미널 또는 대화 ID가 바뀌었습니다.")
            }
        }
        var confirmedMember = member
        if replacing || checked.tabShell != nil { confirmedMember.tabShell = checked.tabShell }
        confirmedMember.conversationID = uuid.uuidString.lowercased()
        confirmedMember.cwd = checked.workingDirectory
        confirmedMember.runtimeID = runtime
        confirmedMember.providerHome = home
        let latest = try store.load()
        try checkClear(runtime)
        guard let gi = latest.firstIndex(where: { $0.id == groupID }),
              let mi = latest[gi].members.firstIndex(where: { $0.id == memberID }),
              latest[gi].members[mi] == member || latest[gi].members[mi] == confirmedMember else {
            throw AppError.message("조회 중 그룹 연결이 바뀌었습니다. 다시 조회해주세요.")
        }
        if expectedGroup != nil {
            var originalGroup = latest[gi]
            originalGroup.members[mi] = member
            guard originalGroup.sameMembership(as: group) else { throw AppError.message("조회 중 그룹 연결이 바뀌었습니다. 다시 조회해주세요.") }
        }
        let conflicts = latest[gi].members.filter { other in
            other.id != memberID && (other.runtimeID == runtime ||
                (other.agent == member.agent && other.providerHome == home && UUID(uuidString: other.conversationID) == uuid))
        }
        var next = latest
        next[gi].members[mi] = confirmedMember
        if !conflicts.isEmpty {
            guard !groupClearActive(groupID), replacing || SessionGroupMatching.ownsTerminal(member, checked), latest[gi].sameMembership(as: group), conflicts.count == 1, let duplicate = conflicts.first,
                  duplicate.runtimeID == runtime, duplicate.agent == member.agent, duplicate.providerHome == home,
                  UUID(uuidString: duplicate.conversationID) == uuid,
                  !group.isLeader(duplicate.id), group.children(of: duplicate.id).isEmpty,
                  duplicate.assignedParentIDs == nil || group.parentIDs(of: duplicate.id) == group.parentIDs(of: member.id),
                  duplicate.parentMemberID == nil || duplicate.parentMemberID == member.parentMemberID else {
                throw AppError.message("확인한 세션 ID가 이미 이 그룹의 다른 구성원에 연결되어 있습니다.")
            }
            let box = try groupMailbox()
            guard try box.list(groupID: groupID, memberID: duplicate.id, includeAcknowledged: true, limit: 1).isEmpty,
                  try box.list(groupID: groupID, memberID: duplicate.id, outbox: true, includeAcknowledged: true, limit: 1).isEmpty,
                  try !groupOrchestration().assignments.contains(where: { $0.groupID == groupID && ($0.workerMemberID == duplicate.id || $0.parentMemberID == duplicate.id) }) else {
                throw AppError.message("중복 구성원에 연결된 메시지나 작업 기록이 있어 병합을 보류했습니다.")
            }
            next[gi].members.removeAll { $0.id == duplicate.id }
        }
        if let review, UUID(uuidString: review.target.beforeID) != uuid,
           latestMemberClear(groupID: groupID, memberID: memberID)?.job.id == review.job.id {
            try await finishGroupClear(review.job, target: review.target, current: current, newID: uuid.uuidString.lowercased()) {
                if next != latest { try store.save(next, expected: latest) }
            }
            return SessionGroupIdentityRefresh(conversationID: uuid.uuidString.lowercased(), mergedMemberID: conflicts.first?.id, changed: UUID(uuidString: member.conversationID) != uuid)
        }
        if next != latest { try store.save(next, expected: latest) }
        var confirmed = checked
        confirmed.conversationID = confirmedMember.conversationID
        confirmed.providerHome = home
        rememberCodexDirectories([confirmed])
        if verifiedInTab {
            let rollout = connection.conversationID.flatMap(UUID.init(uuidString:))
            groupStatusIdentities[runtime] = GroupStatusIdentity(session: current, conversationID: id, home: home,
                                                               contradictedRollout: rollout == uuid ? nil : rollout, terminalName: verifiedName)
            clearFencedCodexVerification(runtime)
        } else if isCodex, UUID(uuidString: groupStatusIdentities[runtime]?.conversationID ?? "") != uuid {
            groupStatusIdentities.removeValue(forKey: runtime)
            clearFencedCodexVerification(runtime)
        }
        if !replacing, member.runtimeID == runtime, UUID(uuidString: member.conversationID) != uuid {
            autosaveClearedConversation(confirmed,
                                        previous: [member.conversationID], groupID: groupID, memberID: memberID)
            wakeGroupMailbox(runtime)
            groupDeliveryChanges.notify()
        }
        refreshSessionGroupBadges()
        return SessionGroupIdentityRefresh(conversationID: uuid.uuidString.lowercased(), mergedMemberID: conflicts.first?.id, changed: UUID(uuidString: member.conversationID) != uuid)
    }

    /// A status card can extend above Terminal's visible frame. Capture only
    /// counts, on explicit refresh, without retaining or recording scrollback.
    func groupStatusHistory<T: Sendable>(_ original: AgentSession, project: @escaping @Sendable (String) -> T) async throws -> T? {
        guard original.agent == .codex, original.terminal == .terminal,
              remoteCanRead(original), let adapter = screenAdapters[.terminal], let history = adapter.history else { return nil }
        let verify = remoteProcessVerifier
        let target = ScreenTarget(tty: original.tty, handle: original.screenHandle,
                                  sourcePID: original.pid, sourceStarted: original.started)
        let proof = try await Task.detached(priority: .utility) {
            guard try verify(original) else { throw AppError.message("원래 터미널 연결이 바뀌었습니다.") }
            let text = try await adapter.isolatedRead(.terminal) { try history(target) }
            guard try verify(original) else { throw AppError.message("기록을 읽는 동안 터미널 연결이 바뀌었습니다.") }
            return project(String(text.suffix(160_000)))
        }.value
        try Task.checkCancellation()
        guard !remoteInputStopped, let current = sessions[original.id], current.pid == original.pid,
              current.started == original.started, current.tty == original.tty, current.cwd == original.cwd,
              current.terminal == original.terminal, current.phase != .ended, remoteCanRead(current) else {
            throw AppError.message("조회 중 원래 터미널 연결이 바뀌었습니다. 저장하지 않았습니다.")
        }
        return proof
    }

    func canNavigateCodexStatus(_ session: AgentSession) async -> Bool {
        if session.terminal == .iterm { return screenAdapters[.iterm] != nil }
        guard session.terminal == .terminal, let check = screenAdapters[.terminal]?.canNavigateStatusModal else { return false }
        return await Task.detached(priority: .userInitiated) { check(session.tty) }.value
    }

    func hasBackgroundStatusInput(_ session: AgentSession) -> Bool {
        session.agent == .codex && session.terminal == .terminal && screenAdapters[.terminal]?.backgroundStatusInput != nil
    }

    /// Read a status card or navigate a newly opened Codex status modal.
    package func statusConversationID(_ original: AgentSession,backgroundOnly:Bool = false, markRepeatedCard: Bool = false,
                                      waitForInput: Bool = true, requireIdle: Bool = false, forGroupClear: Bool = false) async throws -> String {
        if original.agent == .codex, waitForInput {try await waitForGroupStatusInput(original,backgroundOnly:backgroundOnly)}
        let runtime = original.id
        guard !sendingMessages.contains(runtime), groupStatusQueries.insert(runtime).inserted else {
            throw RemoteHTTPError(409, "이 터미널의 기존 입력 또는 세션 ID 조회가 끝나기를 기다립니다.",
                                  diagnostics: ["delivery": "not_started", "retryable": "true"])
        }
        defer { groupStatusQueries.remove(runtime) }
        func checkIdle(_ frame: RemoteTerminalFrame) throws {
            if requireIdle, !Self.mailboxIdentityIdleScreen(frame.screen) || frame.question != nil {
                throw RemoteHTTPError(409, "수신 탭이 다른 작업이나 입력을 기다리고 있어 세션 ID 조회를 보류했습니다.", diagnostics: ["delivery": "not_started"])
            }
        }
        // The selected tab can change while Codex renders. Use the original
        // tab for navigation even if the query started in the selected tab.
        let exactTab = hasBackgroundStatusInput(original)
        let backgroundModal = backgroundOnly && exactTab
        let before = backgroundModal ? try await readGroupTerminalFrame(original) :
            try await remoteTerminal(sessionID: runtime, realtime: true, textOnly: original.agent == .codex, requireFresh: original.agent == .codex)
        try checkIdle(before)
        if original.agent == .codex {
            if let page = CodexStatusIdentity.modalPage(before.screen) {
                guard !forGroupClear else { throw AppError.message("이미 열려 있는 상태 창을 닫은 뒤 초기화해주세요.") }
                if page == .overview, await canNavigateCodexStatus(original) {
                    return try await finishCodexStatusModal(original, frame: before, page: page, restoreOverview: true)
                }
                guard case .session(let id?) = page else {
                    throw AppError.message("열려 있는 Session status의 Session 탭에서 ID가 보일 때 갱신해주세요.")
                }
                return id.uuidString.lowercased()
            }
            if exactTab {
                guard before.streamID != nil, remoteStreams[runtime]?.identity != nil else {
                    throw AppError.message("상태 조회 전 원래 Terminal 탭의 입력 연결을 확인하지 못했습니다.")
                }
            }
            if !backgroundModal, original.terminal == .terminal, screenAdapters[.terminal]?.canNavigateStatusModal != nil,
               !(await canNavigateCodexStatus(original)) {
                throw AppError.message("이 Terminal 탭에서는 상태 창을 닫을 수 없습니다. 해당 탭의 Session status → Session을 표시한 뒤 갱신해주세요.")
            }
        }
        let ready = original.agent == .codex ? CodexStatusIdentity.canQuery(before.screen) :
            SystemSafetyComposer.capture(before.screen, agent: original.agent, text: "/status") != nil &&
                PromptDetector.normalizedLines(before.screen).last(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("❯") })?.trimmingCharacters(in: .whitespaces) == "❯"
        guard ready else {
            let phase = ActivityDetector.detect(before.screen, agent: original.agent).phase
            let reason = phase == .working && original.agent != .codex ? "작업 중인 터미널에는 조회 명령을 추가하지 않습니다. 작업이 끝난 뒤 갱신해주세요." :
                phase == .input ? "터미널 입력창에 작성 중인 내용이 있습니다. 비운 뒤 다시 갱신해주세요." :
                "빈 입력창의 대기 상태를 확인하지 못했습니다. 질문·메뉴를 닫고 현재 터미널 화면을 확인해주세요."
            throw AppError.message(reason)
        }
        // In a bounded Terminal history, appending an identical card can evict
        // the previous one. Establish an observable boundary before dispatch.
        var hasDirectoryBoundary = false
        if markRepeatedCard, original.agent == .codex, original.terminal == .terminal {
            let hasPriorCard: Bool
            if !CodexStatusIdentity.cards(before.screen).isEmpty { hasPriorCard = true }
            else { hasPriorCard = (try? await groupStatusHistory(original) { !CodexStatusIdentity.cards($0).isEmpty }) == true }
            if hasPriorCard {
                _ = try await sendOriginalTerminalMessage(original, object: ["text": "/pwd", "revision": before.revision],
                    codexStatusQuery: true, textOnly: true, backgroundOnly: backgroundOnly, preflight: { try checkIdle($0) })
                for _ in 0..<15 {
                    try await Task.sleep(for: .milliseconds(120))
                    let frame = try await remoteTerminal(sessionID: runtime, realtime: true, textOnly: true, requireFresh: true)
                    if CodexStatusIdentity.directoryBoundary(frame.screen, cwd: original.cwd) == .ready {
                        hasDirectoryBoundary = true
                        break
                    }
                }
                // The /pwd dispatch takes the normal input cooldown. Honor it
                // (and any user keystrokes) before composing the second command.
                try await waitForGroupStatusInput(original, backgroundOnly: backgroundOnly)
            }
        }
        var baseline = before.screen
        var historyBefore: CodexStatusIdentity?
        _ = try await sendOriginalTerminalMessage(original, object: ["text": "/status", "revision": before.revision], codexStatusQuery: original.agent == .codex, textOnly: original.agent == .codex, backgroundOnly:backgroundOnly, callerConfirmsCommand:true, preflight: { frame in
            guard original.agent == .codex else { return }
            try checkIdle(frame)
            // Record the baseline for this send attempt. A prior /status can
            // finish while the new request is locating the original tab.
            baseline = frame.screen
            hasDirectoryBoundary = hasDirectoryBoundary && CodexStatusIdentity.directoryBoundary(frame.screen, cwd: original.cwd) == .ready
            let previous = try? await self.groupStatusHistory(original) { text in
                (CodexStatusIdentity(screen: text), CodexStatusIdentity.directoryBoundary(text, cwd: original.cwd))
            }
            hasDirectoryBoundary = hasDirectoryBoundary && previous?.1 == .ready
            historyBefore = previous?.0
            guard let current = self.sessions[runtime] else { throw RemoteHTTPError(409, "원래 터미널 연결이 바뀌었습니다.") }
            if backgroundModal {
                guard frame.streamID == before.streamID, CodexStatusIdentity.modalPage(frame.screen) == nil,
                      !forGroupClear || ActivityDetector.detect(frame.screen, agent: .codex).phase != .working else {
                    throw RemoteHTTPError(409, "상태 조회 전에 원래 탭의 입력 상태가 바뀌었습니다.")
                }
            } else if original.terminal == .terminal, self.screenAdapters[.terminal]?.canNavigateStatusModal != nil,
               !(await self.canNavigateCodexStatus(original)) { throw AppError.message("상태 창을 닫을 수 있는 원래 Terminal 탭을 확인해주세요.") }
            if let reason = await self.groupStatusBlockReason(current,backgroundOnly:backgroundOnly) { throw RemoteHTTPError(409, reason.message) }
        })
        sendingMessages.insert(runtime); defer { sendingMessages.remove(runtime) }
        let visibleBefore = original.agent == .codex ? CodexStatusIdentity(screen: baseline) : nil
        if let visibleBefore { historyBefore?.counts.merge(visibleBefore.counts, uniquingKeysWith: max) }
        // Once /status has been delivered, finish restoring the tab even if
        // the user dismisses the profile sheet while the modal is opening.
        if original.agent == .codex {
            let result = try await Task { @MainActor in
                try await collectStatusConversation(original, stream: before.streamID, baseline: baseline, visibleBefore: visibleBefore,
                                                    historyBefore: historyBefore, hasDirectoryBoundary: hasDirectoryBoundary, backgroundModal: exactTab)
            }.value
            try Task.checkCancellation()
            return result
        }
        return try await collectStatusConversation(original, stream: before.streamID, baseline: baseline, visibleBefore: nil,
                                                   historyBefore: nil, hasDirectoryBoundary: false)
    }

    private func collectStatusConversation(_ original: AgentSession, stream: String?, baseline: String, visibleBefore: CodexStatusIdentity?,
                                           historyBefore: CodexStatusIdentity?, hasDirectoryBoundary: Bool, backgroundModal: Bool = false) async throws -> String {
        let runtime = original.id
        for attempt in 0..<60 {
            try await Task.sleep(for: .milliseconds(200))
            guard let current = sessions[runtime], current.pid == original.pid, current.started == original.started,
                  current.cwd == original.cwd, current.tty == original.tty, current.phase != .ended else {
                throw AppError.message("조회 중 원래 터미널 연결이 바뀌었습니다. 저장하지 않았습니다.")
            }
            let frame = original.agent == .codex ? try await readGroupTerminalFrame(original, restoringStatus: backgroundModal) :
                try await remoteTerminal(sessionID: runtime, realtime: true, textOnly: original.agent == .codex, requireFresh: original.agent == .codex)
            if let visibleBefore {
                guard frame.streamID == stream else { throw AppError.message("조회 중 원래 터미널 연결이 바뀌었습니다.") }
                if let page = CodexStatusIdentity.modalPage(frame.screen) {
                    return try await finishCodexStatusModal(original, frame: frame, page: page, backgroundModal: backgroundModal)
                }
                let visibleCards = CodexStatusIdentity.cards(frame.screen)
                // Moving an older card into the visible region is not a new
                // response. A result must exceed what was already present in
                // the original tab, including available scrollback.
                if let id = visibleBefore.freshThread(in: visibleCards),
                   visibleCards[id, default: 0] > (historyBefore?.counts[id] ?? 0) { return id }
            } else if let id = SessionGroupTerminalStatus.freshConversationID(before: baseline, after: frame.screen, agent: original.agent) { return id }
            // Never infer freshness from a UUID merely becoming visible after
            // scrolling. Both snapshots must show a newly appended full card.
            // At most three fallback reads per explicit query, never per poll.
            if [4, 29, 59].contains(attempt), let historyBefore,
               let after = try? await groupStatusHistory(original, project: { text in
                   (CodexStatusIdentity.cards(text), CodexStatusIdentity.directoryBoundary(text, cwd: original.cwd))
               }) {
                if hasDirectoryBoundary, case let .card(id) = after.1 { return id }
                if let id = historyBefore.freshThread(in: after.0) { return id }
            }
        }
        throw AppError.message("터미널의 /status 화면에서 세션 ID를 확인하지 못했습니다. 기존 ID를 유지합니다.")
    }

    private func finishCodexStatusModal(_ original: AgentSession, frame: RemoteTerminalFrame,
                                        page: CodexStatusIdentity.ModalPage, restoreOverview: Bool = false, backgroundModal: Bool = false) async throws -> String {
        var current = frame
        func read() async throws -> RemoteTerminalFrame {
            try await readGroupTerminalFrame(original, restoringStatus: backgroundModal && !restoreOverview)
        }
        func key(_ kind: RemoteTerminalInput.Kind) async throws {
            let changed = AppError.message("조회 중 상태 화면이 바뀌었습니다.")
            guard let expected = CodexStatusIdentity.modalPage(current.screen) else { throw changed }
            // A repaint (e.g. limits arriving) can race the adapter's final
            // comparison. Reacquire a stable frame only within our own query.
            // Never repeat a sent or uncertain Escape on the underlying turn.
            let retries = restoreOverview || frame.streamID == nil ? 0 : (backgroundModal ? 5 : 3)
            var delay: TimeInterval = 0.12
            for attempt in 0...retries {
                if attempt > 0 { try await Task.sleep(for: .seconds(delay)) }
                try await waitForGroupStatusInput(original, backgroundOnly: true)
                let latest = try await read()
                guard latest.streamID == frame.streamID, latest.question == nil,
                      CodexStatusIdentity.modalPage(latest.screen) == expected else { throw changed }
                guard ScreenTextEquality.identical(latest.screen, current.screen) else {
                    guard attempt < retries else { throw changed }
                    current = latest
                    continue
                }
                do {
                    _ = try await remoteInput(["sessionID": original.id, "revision": latest.revision, "kind": kind.rawValue],
                                              automaticAuthorization: {
                        guard !self.remoteInputStopped, !self.snapshot.paused, self.groupStatusQueries.contains(original.id),
                              let live = self.sessions[original.id], live.pid == original.pid, live.started == original.started,
                              live.tty == original.tty, live.cwd == original.cwd, live.terminal == original.terminal,
                              backgroundModal || !self.nativeUserInputHasPriority(original.id) else {
                            throw AppError.message("조회 중 원래 탭이나 입력 상태가 바뀌었습니다.")
                        }
                    }, authorizationSource: "Codex 세션 ID 조회", codexStatusQuery: backgroundModal, backgroundOnly: backgroundModal)
                    return
                } catch let error as RemoteHTTPError {
                    // A denied IPC reservation never wrote the key. Recheck
                    // the same modal after backoff. An uncertain write must
                    // never be repeated on a possibly resumed conversation.
                    guard attempt < retries, error.diagnostics?["delivery"] == "not_started",
                          error.diagnostics?["reason"] == "screen_changed" ||
                          (backgroundModal && (error.diagnostics?["retryable"] == "true" ||
                                               error.diagnostics?["reason"] == "terminal_focus")) else { throw error }
                    if backgroundModal, error.diagnostics?["reason"] != "screen_changed" {
                        delay = max(min(4, delay * 2), min(15, AutomationIPC.shared.readRetryDelay(ScreenHost.terminal.title)))
                    }
                }
            }
            throw changed
        }
        func nextFrame() async throws -> RemoteTerminalFrame {
            for attempt in 0...5 {
                try await Task.sleep(for: .milliseconds(100))
                let latest = try await read()
                guard latest.streamID == frame.streamID else { throw AppError.message("조회 중 원래 터미널 연결이 바뀌었습니다.") }
                // Terminal can repaint the tabs before drawing the footer.
                // Never use this partial frame as an input target.
                if attempt < 5, backgroundModal, latest.question == nil,
                   latest.screen.contains(">_ Session status"), CodexStatusIdentity.modalPage(latest.screen) == nil,
                   !CodexProgressScreen.emptyComposer(latest.screen) { continue }
                return latest
            }
            throw AppError.message("조회 중 상태 화면이 바뀌었습니다.")
        }
        func restore() async throws {
            if restoreOverview {
                guard case .session = CodexStatusIdentity.modalPage(current.screen) else {
                    throw AppError.message("원래 상태 창에서 Session 탭을 확인하지 못했습니다.")
                }
            }
            try await key(restoreOverview ? .right : .escape)
            // Once delivered, only read. A missing footer during repaint
            // doesn't establish that the underlying composer has returned.
            for _ in 0..<(backgroundModal ? 30 : 12) {
                let latest = try await nextFrame()
                let next = CodexStatusIdentity.modalPage(latest.screen)
                if restoreOverview {
                    if next == .overview { return }
                } else if next == nil, !backgroundModal || CodexProgressScreen.emptyComposer(latest.screen) {
                    return
                }
            }
            throw AppError.message("조회 후 원래 화면을 확인하지 못했습니다. 해당 터미널 탭을 확인해주세요.")
        }
        // The header, tabs and footer can paint before the body in an
        // occluded tab. Wait for that same modal, without resending /status.
        var displayed = page
        if !restoreOverview, displayed == .other || displayed == .session(nil) {
            for _ in 0..<12 {
                current = try await nextFrame()
                guard let next = CodexStatusIdentity.modalPage(current.screen) else {
                    throw AppError.message("조회 중 상태 화면이 바뀌었습니다.")
                }
                displayed = next
                if next == .overview || CodexStatusIdentity.visibleModalSessionID(current.screen) != nil { break }
            }
        }
        if displayed == .overview {
            do { try await key(.left) }
            catch let error as RemoteHTTPError where backgroundModal && !restoreOverview &&
                    error.diagnostics?["delivery"] == "not_started" {
                // The Overview still belongs to this query. Even if we cannot
                // reach Session, do not strand the tab behind our own modal.
                try await restore()
                throw error
            }
            for _ in 0..<12 {
                current = try await nextFrame()
                let next = CodexStatusIdentity.modalPage(current.screen)
                if next == nil || CodexStatusIdentity.visibleModalSessionID(current.screen) != nil { break }
            }
        }
        let id = CodexStatusIdentity.visibleModalSessionID(current.screen)
        try await restore()
        guard let id else { throw AppError.message("Session 탭에서 전체 대화 ID를 읽지 못했습니다.") }
        return id.uuidString.lowercased()
    }

    /// Resolve only each already-discovered process. This never uses thread/list.
    public func refreshGroupTerminals(_ expected: SessionGroup) async throws -> SessionGroup {
        let store = SessionGroupStore(directory: paths.directory)
        let before = try store.load().first { $0.id == expected.id }
        let observed = try await readSessionGroupSessions(reconcile: false)
        let groups = try store.load()
        guard let before, let index = groups.firstIndex(where: { $0.id == expected.id }),
              Set(groups[index].members.map(\.id)) == Set(expected.members.map(\.id)) else {
            throw AppError.message("그룹 구성이 바뀌었습니다. 현재 그룹에서 다시 갱신해주세요.")
        }
        let original = Dictionary(uniqueKeysWithValues: before.members.map { ($0.id, $0) })
        let current = groups[index]
        // A clear owns only its original tab. A newer saved binding also wins over a scan started before it changed.
        let held = current.members.filter { member in
            member != original[member.id] || pendingClear(groupID: current.id, memberID: member.id, runtime: member.runtimeID) != nil ||
                latestMemberClear(groupID: current.id, memberID: member.id)?.target.phase == "needs_review"
        }
        let updated = SessionGroupMatching.followingTerminals(current, live: observed, agents: [.codex, .claude, .agy], excluding: Set(held.map(\.id)))
        if updated != groups[index] {
            var next = groups
            next[index] = updated
            try store.save(next, expected: groups)
            refreshSessionGroupBadges()
        }
        return updated
    }

    /// Visible graphs share validated observations with group tools and with one another.
    public func refreshGroupConnectionObservation() async throws {
        if let cached = groupConnectionObservation, Date().timeIntervalSince(cached.at) < 10 { return }
        _ = try await sessionGroupSessions()
    }

    public func sessionGroupSessions() async throws -> [SessionGroupLiveSession] {
        if let pending = groupIdentityObservationTask { return try await pending.value }
        let epoch = observationEpoch
        let pending = Task {
            defer { if observationEpoch == epoch { groupIdentityObservationTask = nil } }
            var observed = try await readSessionGroupSessions()
            try Task.checkCancellation()
            guard observationEpoch == epoch, !remoteInputStopped else { throw CancellationError() }
            for index in observed.indices {
                updateCodexConnectionIndicator(&observed[index])
            }
            let now = Date()
            let previousStarts = groupConversationStarts
            groupConversationStarts = Dictionary(uniqueKeysWithValues: observed.map { row in
                let id = row.conversationID?.lowercased()
                let previous = previousStarts[row.id]
                return (row.id, (id, previous.map { $0.id == id ? $0.since : now } ?? .distantPast))
            })
            for id in Set(previousStarts.keys).union(groupConversationStarts.keys)
                where previousStarts[id]?.id != groupConversationStarts[id]?.id {
                clearFencedCodexVerification(id)
            }
            groupReadScreens = groupReadScreens.filter { groupConversationStarts[$0.key] != nil }
            groupConnectionObservation = (now, observed)
            return observed
        }
        groupIdentityObservationTask = pending
        return try await pending.value
    }

    func isBackgroundGroupSession(_ session: AgentSession) -> Bool {
        session.terminal == .claudeBackground || claudeParents[session.id] != nil || registeredBackgroundClaude.contains(session.id)
    }

    func readSessionGroupSessions(runtimeID: String? = nil, selectedIDs: Set<String>? = nil, reconcile: Bool = true, useStatusCache: Bool = true, priority: TaskPriority = .utility) async throws -> [SessionGroupLiveSession] {
        let epoch = observationEpoch
        let candidates = runtimeID.map { sessions[$0].map { [$0] } ?? [] } ?? selectedIDs.map { $0.compactMap { sessions[$0] } } ?? Array(sessions.values)
        let originals = candidates.filter { $0.agent != .shell && $0.phase != .ended && $0.pid > 0 && !isBackgroundGroupSession($0) }
        guard !originals.isEmpty || runtimeID == nil else { return [] }
        guard originals.count <= 512 else { throw AppError.message("세션이 너무 많아 그룹 구성을 확인하지 못했습니다.") }
        let readGroup = groupProcessReader, readOne = singleProcessReader
        let selectedPIDs = Set(originals.map(\.pid)), pid = runtimeID == nil ? nil : originals.first?.pid
        let reader: @Sendable () throws -> [ProcessRecord] = {
            if let pid { return try readOne(pid) }
            return try readGroup(selectedPIDs)
        }
        // Discovery already recorded the process identities. Resolve metadata
        // from those records, then verify against the OS after the async reads.
        let discovered = ProcessDiscovery.index(self.records)
        let records: [Int32: ProcessRecord]
        if usesNativeGroupProcessReader, originals.allSatisfy({ original in
            guard let record = discovered[original.pid] else { return false }
            return record.key == original.id && record.agent == original.agent && "/dev/" + record.tty == original.tty
        }) {
            records = discovered
        } else {
            records = try await Task.detached(priority: priority) { ProcessDiscovery.index(try reader()) }.value
        }
        let agySnapshot = agyEvents
        let inputs = originals.compactMap { original -> (AgentSession, ProcessRecord)? in
            guard let record = records[original.pid], record.key == original.id, record.agent == original.agent,
                  "/dev/" + record.tty == original.tty else { return nil }
            return (original, record)
        }
        let rows = try await collectGroupMetadata(inputs, agySnapshot: agySnapshot, priority: priority)
        let byPID = try await Task.detached(priority: priority) { ProcessDiscovery.index(try reader()) }.value
        try Task.checkCancellation()
        guard observationEpoch == epoch, !remoteInputStopped else { throw CancellationError() }
        // Maintenance may inspect the old rollout to confirm or retry an issued clear.
        // Published metadata must never advertise it as the current conversation.
        let issuedClears = (groupClearOperations ?? []).flatMap(\.targets).filter { $0.phase == "issued" }
        let observed = rows.compactMap { observation, environment -> SessionGroupLiveSession? in
            guard let current = sessions[observation.id], current.phase != .ended, !isBackgroundGroupSession(current),
                  current.pid == observation.session.pid, current.started == observation.session.started,
                  current.tty == observation.session.tty, current.cwd == observation.session.cwd,
                  current.agent == observation.session.agent,
                  current.codexApprovalBinding?.threadID == observation.session.codexApprovalBinding?.threadID,
                  let process = byPID[current.pid], process.key == observation.id, process.agent == current.agent, "/dev/" + process.tty == current.tty else { return nil }
            var result = observation
            result.session = current
            if current.agent == .agy, agySnapshot[current.id]?.revision != agyEvents[current.id]?.revision {
                result.conversationID = agyEvents[current.id]?.conversationId
            }
            result.tabShell = SessionGroupTabShell.observe(current, process: process, records: byPID, environment: environment)
            if current.agent == .codex, let home = result.providerHome,
               groupMCPIdentities.values.contains(where: { $0.runtimeID == current.id && $0.home != home }) {
                // A return to an earlier home must not revive a receipt from before the switch.
                groupMCPIdentities = groupMCPIdentities.filter { $0.value.runtimeID != current.id || $0.value.home == home }
            }
            if let status = groupStatusIdentities[current.id], !status.matches(current, home: result.providerHome) {
                groupStatusIdentities.removeValue(forKey: current.id)
            }
            let excluded = invalidatedGroupConversationIDs[current.id] ?? []
            if let observedID = result.conversationID.flatMap(UUID.init(uuidString:)), excluded.contains(observedID) {
                result.conversationID = nil
            }
            let mcp = current.agent == .codex ? groupMCPIdentity(for: current, home: result.providerHome) : nil
            let status = groupStatusIdentities[current.id]
            let observedID = result.conversationID.flatMap(UUID.init(uuidString:))
            let statusID = status.flatMap { UUID(uuidString: $0.conversationID) }
            let confirmsReceipt = status?.contradictedRollout != nil && (mcp?.conversationID == statusID || observedID == status?.contradictedRollout)
            if let mcp, let id = mcp.conversationID, !result.providerIdentityAmbiguous, !excluded.contains(id), !confirmsReceipt {
                if observedID == nil || observedID == id {
                    if statusID != id || status == nil {
                        groupStatusIdentities[current.id] = GroupStatusIdentity(session: current, conversationID: id.uuidString.lowercased(),
                                                                               home: mcp.home, fromMCP: true)
                    }
                    if observedID == nil {
                        result.conversationID = id.uuidString.lowercased()
                        result.providerHome = mcp.home
                        result.codexIdentityFromMCP = true
                    }
                } else if observedID != statusID {
                    groupStatusIdentities.removeValue(forKey: current.id)
                }
            } else if useStatusCache, let status, let statusID, !excluded.contains(statusID), !result.providerIdentityAmbiguous {
                let nameChanged = status.terminalName.map { name in
                    current.terminalTitle != status.session.terminalTitle &&
                        CodexProfileConversationBinding.terminalName(current.terminalTitle, cwd: current.cwd) != name
                } ?? false
                if !nameChanged && (observedID == nil || observedID == status.contradictedRollout) {
                    result.conversationID = status.conversationID
                    result.providerHome = result.providerHome ?? status.home
                } else if nameChanged || observedID != statusID {
                    groupStatusIdentities.removeValue(forKey: current.id)
                }
            }
            applyCodexDirectory(to: &result, original: observation.session)
            // A scoped refresh can see a replacement before the next full scan.
            if let indicator = codexConnectionIndicators[current.id],
               result.providerIdentityAmbiguous || result.providerHome != indicator.home ||
               result.conversationID.map({ UUID(uuidString: $0) != indicator.id }) == true {
                codexConnectionIndicators.removeValue(forKey: current.id)
            }
            if let id = result.conversationID.flatMap(UUID.init(uuidString:)), isRetiredCodexConversation(current.id, id: id) || useStatusCache && issuedClears.contains(where: {
                $0.identifies(current) && $0.providerHome == result.providerHome && UUID(uuidString: $0.beforeID) == id
            }) {
                result.conversationID = nil
                result.codexDirectory = nil
            }
            return result
        }.sorted { $0.session.displayedTerminalTitle.localizedStandardCompare($1.session.displayedTerminalTitle) == .orderedAscending }
        // An uncached verification can still see the predecessor during a
        // write. Keep it out of the directory used by the session list.
        rememberCodexDirectories(observed.filter { row in
            !issuedClears.contains { $0.identifies(row.session) && $0.providerHome == row.providerHome }
        })
        if useStatusCache, !profileClearOrigins.isEmpty {
            for row in observed where profileClearOrigins[row.id] != nil { finishManualProfileClear(row) }
        }
        guard reconcile else { return observed }
        let groupStore = SessionGroupStore(directory: paths.directory), saved = try groupStore.load()
        if useStatusCache, runtimeID == nil, selectedIDs == nil {
            try resumeDelayedGroupClears(saved, live: observed, sources: rows.map { $0.0 })
        }
        let available = saved.filter { !groupClearActive($0.id) }
        let codex = Dictionary(uniqueKeysWithValues: CodexGroupIdentity.refreshed(available, live: observed).map { ($0.id, $0) })
        var refreshed = saved.map { codex[$0.id] ?? $0 }
        // A background identity refresh must not release work before the selected model is restored.
        for gi in refreshed.indices where refreshed[gi] != saved[gi] {
            for mi in refreshed[gi].members.indices {
                let candidate = refreshed[gi].members[mi]
                guard let original = saved[gi].members.first(where: { $0.id == candidate.id }),
                      original.conversationID != candidate.conversationID,
                      let target = latestMemberClear(groupID: refreshed[gi].id, memberID: candidate.id)?.target,
                      target.awaitingModelReview, target.runtimeID == candidate.runtimeID,
                      target.afterID?.caseInsensitiveCompare(candidate.conversationID) == .orderedSame else { continue }
                refreshed[gi].members[mi] = original
            }
        }
        let manual = refreshed.filter { !groupClearActive($0.id) }
        let claude = Dictionary(uniqueKeysWithValues: SessionGroupMatching.refreshedClaude(manual, live: observed).map { ($0.id, $0) })
        refreshed = refreshed.map { claude[$0.id] ?? $0 }
        for gi in refreshed.indices where !groupClearActive(refreshed[gi].id) {
            for mi in refreshed[gi].members.indices {
                let member = refreshed[gi].members[mi]
                guard refreshed[gi].isLeader(member.id), let live = SessionGroupMatching.match(member, in: observed),
                      live.id == member.runtimeID, let tab = live.tabShell else { continue }
                refreshed[gi].members[mi].tabShell = tab
            }
        }
        var remaining:[TerminalProfileGroupAttachment]=[]
        for attachment in profileGroupAttachments where attachment.expires > Date() {
            guard let gi=refreshed.firstIndex(where:{$0.id==attachment.groupID}),
                  let mi=refreshed[gi].members.firstIndex(where:{$0.id==attachment.memberID}) else{continue}
            let member=refreshed[gi].members[mi]
            guard member.agent.rawValue==attachment.entry.agent,member.cwd==attachment.entry.cwd,
                  member.conversationID==attachment.entry.conversationID else{continue}
            guard let live=attachment.match(observed) else{remaining.append(attachment);continue}
            guard !refreshed[gi].members.contains(where:{$0.id != member.id && $0.runtimeID==live.id}) else{continue}
            refreshed[gi].members[mi].tabShell=live.tabShell
            refreshed[gi].members[mi].runtimeID=live.id
            refreshed[gi].members[mi].providerHome=live.providerHome ?? TerminalProfileGroup.normalizedHome(attachment.entry.providerHome,agent:attachment.entry.agent)
        }
        if refreshed != saved {
            try groupStore.save(refreshed, expected: saved)
            for (oldGroup, group) in zip(saved, refreshed) where oldGroup != group {
                for member in group.members {
                    guard let old = oldGroup.members.first(where: { $0.id == member.id }),
                          old.conversationID != member.conversationID, let runtime = member.runtimeID, old.runtimeID == runtime,
                          let row = observed.first(where: { $0.id == runtime && $0.conversationID == member.conversationID }) else { continue }
                    autosaveClearedConversation(row, previous: [old.conversationID], groupID: group.id, memberID: member.id)
                    wakeGroupMailbox(runtime)
                    groupDeliveryChanges.notify()
                }
            }
        }
        profileGroupAttachments=remaining
        return observed
    }

    func sessionGroupCaller(_ object: JSONObject, observed: [SessionGroupLiveSession], recovery: Bool = false) async throws -> (session: SessionGroupLiveSession, attribution: String) {
        if let id = object["sessionID"] as? String, let session = sessions[id], session.agent == .claude,
           isBackgroundGroupSession(session) || !observed.contains(where: { $0.id == id }) {
            throw RemoteHTTPError(409, "그룹을 호출한 Claude의 독립 터미널을 확인하지 못했습니다.")
        }
        let claimed = object["conversationID"] as? String
        guard claimed == nil || UUID(uuidString: claimed!) != nil else { throw RemoteHTTPError(400, "현재 대화의 UUID를 확인해주세요.") }
        if object["agentKind"] as? String == AgentKind.codex.rawValue,
           let proof = object["codexCallerConversationID"] as? String,
           let uuid = UUID(uuidString: proof), let home = object["codexCallerHome"] as? String,
           home.hasPrefix("/"), !home.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            guard let claimed, UUID(uuidString: claimed) == uuid else {
                throw RemoteHTTPError(409, "지정한 대화 ID가 이 Codex 호출의 대화와 다릅니다.")
            }
            let source = object["codexCallerSource"] as? String
            let delegated = source == CodexGroupDelegation.source
            let effectiveID: UUID
            if delegated {
                guard case .child(let ancestry?) = await CodexGroupDelegation.lineage(of: uuid, home: home),
                      ancestry.matches(object, child: uuid) else {
                    throw RemoteHTTPError(403, "서브에이전트와 원래 구성원 대화의 연결이 종료되었거나 바뀌었습니다.")
                }
                effectiveID = ancestry.root
            } else { effectiveID = uuid }
            let endpoints = observed.filter { $0.session.agent == .codex && $0.session.phase != .ended &&
                $0.providerHome == home && $0.conversationID.flatMap(UUID.init(uuidString:)) == effectiveID }
            if delegated && (endpoints.count > 1 || endpoints.first?.providerIdentityAmbiguous == true) {
                throw RemoteHTTPError(409, "원래 구성원의 Codex 터미널을 유일하게 확인하지 못했습니다.")
            }
            var endpoint: SessionGroupLiveSession
            if endpoints.count == 1, let live = endpoints.first {
                endpoint = live
            } else {
                let caller = AgentSession(id: "codex-mcp:" + home + ":" + effectiveID.uuidString, agent: .codex, pid: 0,
                                          started: "", tty: "", cwd: "", terminal: .unknown)
                endpoint = .init(session: caller, conversationID: effectiveID.uuidString, providerHome: home)
            }
            if delegated {
                endpoint.codexGroupDelegate = .init(threadID: uuid, requiresLeader: !CodexGroupDelegation.memberTools.contains(object["tool"] as? String ?? ""))
                return (endpoint, CodexGroupDelegation.source)
            }
            return (endpoint, source == "codex_exec_context" ? "codex_exec_context" : "codex_mcp_metadata")
        }
        if let direct = (object["sessionID"] as? String).flatMap({ id in observed.first { $0.id == id } }) {
            if let claimed, !(recovery && direct.conversationID == nil), UUID(uuidString: claimed) != direct.conversationID.flatMap(UUID.init(uuidString:)) {
                throw RemoteHTTPError(409, "지정한 대화 ID가 현재 세션과 다릅니다. conversationID에는 이 도구를 호출하는 세션 자신의 대화 ID만 넣을 수 있습니다. 다른 구성원의 대화 ID와 memberID는 get_session_groups 결과의 members에서 확인하세요.")
            }
            return (direct, "process")
        }
        guard object["agentKind"] as? String != AgentKind.agy.rawValue, let claimed, let uuid = UUID(uuidString: claimed),
              let kindText = object["agentKind"] as? String, let kind = AgentKind(rawValue: kindText), kind != .shell else {
            throw RemoteHTTPError(409, "공유 서버에서 현재 세션을 자동 확인하지 못했습니다. 현재 대화 UUID를 지정해주세요.")
        }
        let claimedHome = kind == .codex ? object["codexCallerHome"] as? String : nil
        let matches = observed.filter { $0.session.agent == kind && $0.providerHome != nil &&
            (claimedHome == nil || claimedHome == $0.providerHome) && $0.conversationID.flatMap(UUID.init(uuidString:)) == uuid }
        if matches.isEmpty, kind == .codex, let home = object["codexCallerHome"] as? String,
           home.hasPrefix("/"), (object["codexCallerConversationID"] as? String).flatMap(UUID.init(uuidString:)) == uuid {
            let caller = AgentSession(id: "codex-mcp:" + home + ":" + uuid.uuidString, agent: .codex, pid: 0,
                                      started: "", tty: "", cwd: "", terminal: .unknown)
            let attribution = object["codexCallerSource"] as? String == "codex_exec_context" ? "codex_exec_context" : "codex_mcp_metadata"
            return (.init(session: caller, conversationID: uuid.uuidString, providerHome: home), attribution)
        }
        guard matches.count == 1, let found = matches.first else {
            throw RemoteHTTPError(409, "지정한 대화에 일치하는 실행 세션을 유일하게 확인하지 못했습니다.")
        }
        return (found, "provided_conversation_id")
    }

    func groupMemberIsCaller(_ member: SessionGroupMember, in group: SessionGroup, caller: SessionGroupLiveSession, observed: [SessionGroupLiveSession]) -> Bool {
        if let delegate = caller.codexGroupDelegate {
            guard !delegate.requiresLeader || group.isLeader(member.id), member.providerHome == caller.providerHome,
                  let id = UUID(uuidString: member.conversationID), id == caller.conversationID.flatMap(UUID.init(uuidString:)) else { return false }
            if caller.session.pid == 0, let current = SessionGroupMatching.connection(member, in: observed),
               current.providerIdentityAmbiguous || current.conversationID.flatMap(UUID.init(uuidString:)).map({ $0 != id }) == true {
                return false
            }
        }
        if caller.session.pid == 0, caller.session.agent == .codex {
            return member.agent == .codex && member.providerHome == caller.providerHome &&
                UUID(uuidString: member.conversationID) == caller.conversationID.flatMap(UUID.init(uuidString:))
        }
        return SessionGroupMatching.match(member, in: observed)?.id == caller.id
    }

    private func recoveryMember(in group: SessionGroup, caller: SessionGroupLiveSession, observed: [SessionGroupLiveSession]) -> SessionGroupMember? {
        let verified = group.members.filter { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }
        if !verified.isEmpty { return verified.count == 1 ? verified.first : nil }
        guard caller.session.pid > 0, caller.codexGroupDelegate == nil else { return nil }
        let candidates = group.members.filter { member in
            if member.runtimeID == caller.id, SessionGroupMatching.connection(member, in: observed)?.id == caller.id {
                return caller.conversationID == nil || group.isLeader(member.id)
            }
            return group.isLeader(member.id) && SessionGroupMatching.replacement(member, in: observed, selected: nil)?.id == caller.id
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private func canReconnectGroupMember(_ member: SessionGroupMember, group: SessionGroup, caller: SessionGroupLiveSession,
                                         callerMember: SessionGroupMember, observed: [SessionGroupLiveSession]) -> Bool {
        guard caller.codexGroupDelegate == nil else { return false }
        if !groupMemberIsCaller(callerMember, in: group, caller: caller, observed: observed) {
            return member.id == callerMember.id && recoveryMember(in: group, caller: caller, observed: observed)?.id == member.id
        }
        guard SessionGroupMatching.connection(member, in: observed) != nil ||
                (groupMemberIsCaller(callerMember, in: group, caller: caller, observed: observed) &&
                 SessionGroupMatching.replacement(member, in: observed, selected: nil) != nil) else { return false }
        return member.id == callerMember.id || group.canDirect(callerMember.id, worker: member.id) ||
            group.leaderMemberID == nil
    }

    private func reconnectGroupMember(_ object: JSONObject, groupID: UUID, memberID: UUID) async throws -> JSONObject {
        let observed = try await sessionGroupSessions()
        let (caller, _) = try await sessionGroupCaller(object, observed: observed, recovery: true)
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              let callerMember = recoveryMember(in: group, caller: caller, observed: observed),
              let member = group.members.first(where: { $0.id == memberID }) else {
            throw RemoteHTTPError(403, "현재 세션의 그룹과 구성원을 확인해주세요. get_session_groups로 다시 조회할 수 있습니다.")
        }
        guard canReconnectGroupMember(member, group: group, caller: caller, callerMember: callerMember, observed: observed) else {
            throw RemoteHTTPError(409, "재연결할 수 있는 원래 터미널을 확인하지 못했거나 재연결 권한이 없습니다. canReconnect가 true인 구성원만 재연결할 수 있습니다. 종료된 터미널은 자동으로 다시 실행하지 않습니다.")
        }
        let repairedSelf = member.id == callerMember.id && !groupMemberIsCaller(member, in: group, caller: caller, observed: observed)
        let refreshed = try await refreshSessionGroupMemberID(groupID: groupID, memberID: memberID, expectedGroup: group,
                                                              expectedConversationID: repairedSelf ? caller.conversationID : nil, expectedRuntimeID: repairedSelf ? caller.id : nil)
        let fresh = try await readSessionGroupSessions(reconcile: false)
        guard let updated = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID })?.members.first(where: { $0.id == memberID }),
              let live = SessionGroupMatching.match(updated, in: fresh), live.id == updated.runtimeID,
              let id = live.conversationID, UUID(uuidString: id) == UUID(uuidString: refreshed.conversationID) else {
            throw RemoteHTTPError(409, "갱신 후 연결이 바뀌어 재연결을 확인하지 못했습니다. get_session_groups로 다시 확인해주세요.")
        }
        return ["groupID": groupID.uuidString, "memberID": memberID.uuidString, "connected": true,
                "conversationID": id, "transport": "local_terminal", "message": "같은 Mac의 원래 터미널에서 현재 세션 ID와 연결을 확인했습니다."]
    }

    func refreshGroupWaits() {
        groupWaitTimer?.cancel()
        groupWaitTimer = nil
        let delay: TimeInterval
        do {
            let box = try groupMailbox()
            if try box.pendingCount > 0 || box.hasOutstandingQuestions { scheduleGroupMailboxDelivery() }
            guard try box.hasUnresolvedWaits() else { return }
            let state = try groupOrchestration()
            try box.transaction { try box.reconcileWaits(assignments: state.assignments) }
            if try box.pendingCount > 0 { scheduleGroupMailboxDelivery() }
            guard let deadline = try box.nextWaitDeadline() else { return }
            delay = max(0.01, deadline.timeIntervalSinceNow)
        } catch { delay = 5 }
        groupWaitTimer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.refreshGroupWaits()
        }
    }

    private func waitRequest(_ object: JSONObject, id: UUID, group: UUID, member: UUID, question: UUID? = nil,
                             box: SessionGroupMailbox, state: SessionGroupOrchestration) throws -> GroupWaitRequest {
        let task: UUID?
        if let explicit = try GroupWaitRequest.uuid(object, "taskID") { task = explicit }
        else if let stored = try box.waitRecord(id) { task = stored.request.task }
        else {
            let current = state.current(groupID: group, workerMemberID: member)
            task = current?.status == .working ? current?.id : nil
        }
        return try GroupWaitRequest.parse(object, id: id, group: group, member: member, task: task, question: question)
    }

    private func groupWaitAction(_ tool: String, object: JSONObject) async throws -> JSONObject {
        guard let group = try GroupWaitRequest.uuid(object, "groupID") else { throw RemoteHTTPError(400, "groupID를 지정해주세요.") }
        let (_, caller) = try await groupMailboxCaller(object, groupID: group)
        let box = try groupMailbox()
        var state = try groupOrchestration()
        if tool == "complete_group_task" {
            guard let id = try GroupWaitRequest.uuid(object, "taskID"),
                  let body = object["summary"] as? String, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.count <= 600,
                  let item = state.assignments.first(where: { $0.id == id && $0.groupID == group && $0.workerMemberID == caller.id && $0.isDelivered }) else {
                throw RemoteHTTPError(400, "본인에게 배정된 작업 ID와 1~600자의 완료 요약을 지정해주세요.")
            }
            if item.status == .working {
                guard try !box.visibleWaits(group).contains(where: { $0.request.task == id && $0.state == "waiting" }) else { throw RemoteHTTPError(409, "해결되지 않은 작업 대기가 있습니다.") }
                state.complete(id: id, completion: WorkCompletion(id: id.uuidString, summary: body))
                try saveGroupOrchestration(state)
                scheduleGroupDelivery()
            } else if item.status == .superseded || item.summary != WorkCompletion(id: id.uuidString, summary: body).summary {
                throw RemoteHTTPError(409, "작업이 교체됐거나 이미 다른 결과로 완료됐습니다.")
            }
            return ["taskID": id.uuidString, "completed": true]
        }
        guard let id = try GroupWaitRequest.uuid(object, "waitID") else { throw RemoteHTTPError(400, "재시도에도 유지할 waitID를 지정해주세요.") }
        let row: GroupWaitRecord
        if tool == "update_group_wait" {
            guard let action = object["action"] as? String, ["externalReady","cancel"].contains(action) else { throw RemoteHTTPError(400, "대기 변경 동작을 확인해주세요.") }
            row = try box.changeWait(id, group: group, member: caller.id, externalReady: action == "externalReady", assignments: state.assignments)
        } else {
            let request = try waitRequest(object, id: id, group: group, member: caller.id, box: box, state: state)
            row = try box.transaction { try box.registerWait(request, assignments: state.assignments) }
        }
        refreshGroupWaits()
        return row.json
    }

    func groupMailbox() throws -> SessionGroupMailbox {
        if let groupMailboxStore { return groupMailboxStore }
        let value = try SessionGroupMailbox(directory: paths.directory)
        groupMailboxStore = value
        return value
    }

    public func clearSessionGroupMessages(groupID: UUID) async throws -> String {
        let groups = try SessionGroupStore(directory: paths.directory).load()
        guard groups.contains(where: { $0.id == groupID }) else { throw AppError.message("그룹을 찾지 못했습니다.") }
        let scope = SessionGroup.downstream(of: groupID, in: groups)
        guard clearingMessageGroups.isDisjoint(with: scope) else { throw AppError.message("이 그룹의 메시지 큐를 비우고 있습니다.") }
        clearingMessageGroups.formUnion(scope)
        defer { clearingMessageGroups.subtract(scope) }
        let box = try groupMailbox()
        // New submissions are excluded by clearingMessageGroups. Let an admitted send persist its receipt first.
        let deadline = Date().addingTimeInterval(10)
        while submittingGroupQueue.values.contains(where: scope.contains) {
            guard Date() < deadline else { throw AppError.message("Codex 대기열 접수 결과를 기다리고 있습니다. 큐 비우기를 다시 요청해주세요.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        let original = try groupOrchestration()
        let queued = (original.queue ?? []).filter { scope.contains($0.assignment.groupID) }
        let working = original.assignments.filter { scope.contains($0.groupID) && $0.status == .working && $0.isDelivered }
        let assignedSessions = Set(working.map(\.workerSessionID))
        let extra = Set(groups.filter { scope.contains($0.id) }.flatMap(\.members).compactMap(\.runtimeID)).filter {
            !assignedSessions.contains($0) && sessions[$0]?.phase == .working
        }
        for id in scope { messageClearRevisions[id] = UUID() }
        let count = try box.clearMessageQueues(groups: scope)
        var state = original
        state.queue?.removeAll { scope.contains($0.assignment.groupID) }
        state.retireAssignments(Set(original.assignments.filter {
            scope.contains($0.groupID) && ($0.status == .completed || $0.status == .working && !$0.isDelivered)
        }.map(\.id)))
        if state != original { try saveGroupOrchestration(state) }
        refreshGroupWaits()
        groupMailboxSignal.notify()
        publish()
        var requested = 0
        var unresolved: [String] = []
        for entry in try box.codexQueueEntries(groups: scope) {
            do {
                guard let session = sessions[entry.runtime], session.agent == .codex else { throw GroupJobProvider.stale() }
                let target = try await questionTransport.prepareQueue(session, entry.conversation)
                guard target.queueAvailable, target.home == entry.home, target.threadID == entry.conversation else { throw GroupJobProvider.stale() }
                try await codexQueue.validate(target, session.cwd)
                let items = try await codexQueue.list(target)
                let matches = items.filter { item in entry.receipt.map { $0 == item.id } ?? (item.clientMessageID == entry.messageID) }
                if !matches.isEmpty {
                    let ids = matches.map(\.id)
                    let deleted = try await codexQueue.delete(target, ids)
                    guard deleted.error == nil, Set(deleted.removed) == Set(ids) else { throw GroupJobProvider.stale() }
                }
                try box.forgetCodexQueue(entry.messageID)
            } catch { unresolved.append(String(entry.messageID.uuidString.prefix(8))) }
        }
        for item in working {
            guard let group = groups.first(where: { $0.id == item.groupID }),
                  let member = group.members.first(where: { $0.id == item.workerMemberID }) else {
                unresolved.append(item.shortID)
                continue
            }
            do {
                let input: JSONObject = ["groupID": group.id.uuidString, "memberID": member.id.uuidString,
                                         "taskID": item.id.uuidString, "tool": "interrupt_group_task"]
                let result = try await interruptGroupTask(input, localGroup: group)
                guard result["escapeSent"] as? Bool == true || result["alreadyRequested"] as? Bool == true ||
                        ["stopping", "stopped", "workerStopRequested"].contains(result["stage"] as? String ?? "") else {
                    throw AppError.message("작업의 중단을 확인해주세요.")
                }
                var latest = try groupOrchestration()
                latest.retireAssignments([item.id])
                try saveGroupOrchestration(latest)
                requested += 1
            } catch { unresolved.append(member.nickname ?? member.title) }
        }
        if !extra.isEmpty {
            let observed = (try? await readSessionGroupSessions(selectedIDs: extra, reconcile: false, useStatusCache: false)) ?? []
            var checked = Set<String>()
            for group in groups where scope.contains(group.id) {
                for member in group.members {
                    guard let runtime = member.runtimeID, extra.contains(runtime), !checked.contains(runtime) else { continue }
                    guard let live = SessionGroupMatching.match(member, in: observed), live.id == runtime,
                          live.conversationID.flatMap(UUID.init(uuidString:)) == UUID(uuidString: member.conversationID) else { continue }
                    checked.insert(runtime)
                    do { if try await interruptActiveGroupConversation(member, group: group, live: live) { requested += 1 } }
                    catch { unresolved.append(member.nickname ?? member.title) }
                }
            }
            unresolved += extra.subtracting(checked).sorted().map { sessions[$0]?.displayedTerminalTitle ?? $0 }
        }
        var detail = "메시지 \(count)개 삭제 · 예약 작업 \(queued.count)개 취소 · 작업 \(requested)개 중단 요청"
        if !unresolved.isEmpty { detail += " · 중단 확인 필요 \(unresolved.count)개 (\(unresolved.joined(separator: ", ")))" }
        return detail
    }

    private func interruptActiveGroupConversation(_ member: SessionGroupMember, group: SessionGroup,
                                                 live: SessionGroupLiveSession) async throws -> Bool {
        let session = live.session
        guard let expected = UUID(uuidString: member.conversationID), live.conversationID.flatMap(UUID.init(uuidString:)) == expected,
              groupWorkerActions.insert(live.id).inserted else { throw GroupJobProvider.stale() }
        defer { groupWorkerActions.remove(live.id) }
        func validate() throws {
            guard clearingMessageGroups.contains(group.id), !snapshot.paused, !remoteInputStopped, !groupClearActive(group.id),
                  let current = sessions[live.id], current.phase != .ended, current.tty == session.tty,
                  current.started == session.started, !current.pendingInTerminal, !sendingMessages.contains(live.id),
                  let saved = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == group.id }),
                  group.sameMembership(as: saved), saved.members.contains(member) else { throw GroupJobProvider.stale() }
        }
        try validate()
        let frame = try await remoteTerminal(sessionID: live.id, realtime: true, textOnly: true, requireFresh: true)
        guard frame.outputReason == nil, frame.inputReason == nil,
              !RemoteMessageReadiness.hasMenu(frame.screen, agent: session.agent) else { throw GroupJobProvider.stale() }
        let phase = ActivityDetector.detect(frame.screen, agent: session.agent).phase
        if phase == .idle && (ActivityDetector.backgroundCount(frame.screen, agent: session.agent) ?? 0) == 0 { return false }
        guard phase == .working, !(await nativeUserInputHasPriority(live.id, backgroundOnly: true)),
              let confirmed = try await readSessionGroupSessions(runtimeID: live.id, reconcile: false, useStatusCache: false).first,
              confirmed.conversationID.flatMap(UUID.init(uuidString:)) == expected, confirmed.providerHome == live.providerHome,
              SessionGroupMatching.match(member, in: [confirmed])?.id == live.id else { throw GroupJobProvider.stale() }
        var input: JSONObject = ["sessionID": live.id, "revision": frame.revision, "kind": "escape"]
        if usesOrcaSnapshot(session), let stream = frame.streamID { input["relay"] = true; input["streamID"] = stream }
        _ = try await remoteInput(input, automaticAuthorization: { try validate() }, authorizationSource: "그룹 메시지 비우기", backgroundOnly: true)
        return true
    }

    @discardableResult
    public func requestSessionGroupNicknames(groupID: UUID, memberIDs: [UUID]?, byUser: Bool = false) throws -> Int {
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }) else { return 0 }
        func key(_ member: UUID) -> String { "groupNicknameRequested:\(groupID.uuidString):\(member.uuidString)" }
        let targets = group.members.filter { member in
            guard memberIDs?.contains(member.id) != false else { return false }
            if byUser { return true }
            guard member.role == nil || member.nickname == nil else { return false }
            guard let previous = store.value(key(member.id)).flatMap(Double.init) else { return true }
            return Date().timeIntervalSince1970 - previous >= Double(groupMessageTTLMinutes * 60)
        }
        guard !targets.isEmpty else { return 0 }
        let box = try groupMailbox()
        var requests: [(recipient: UUID, text: String, scope: String?)] = []
        let leader = group.leaderMemberID.flatMap { id in group.members.contains(where: { $0.id == id }) ? id : nil }
        let everyone = byUser && (memberIDs == nil || targets.count > 1 && targets.count == group.members.count)
        if byUser {
            let button = everyone ? "'전체 다시 정하기'" : "'이 구성원 이름 다시 정하기'"
            for member in targets {
                let text = "AutoApprove 대화 그래프에서 " + button + " 버튼을 눌러 보내는 내 요청이야. groupID " + group.id.uuidString +
                    "에서 본인(memberID " + member.id.uuidString + ")의 닉네임과 역할을 먼저 정해 줘. get_group_status로 현재 역할과 작업을 확인하고 set_group_member_title(groupID, memberID, title, role)로 저장해. title은 겹치지 않는 3~20자 이름, role은 맡은 일 한 줄이야."
                requests.append((member.id, text, member.id.uuidString))
            }
        } else {
            func line(_ member: SessionGroupMember) -> String {
                "memberID \(member.id.uuidString), \(member.agent.title), 작업 폴더 \(member.cwd), 지금 이름 \(member.title.isEmpty ? "(없음)" : member.title), 지금 역할 \(member.role ?? "(없음)")"
            }
            let origin = "그룹에 구성원이 추가되어 AutoApprove가 한 번 보내는 요청입니다. 이미 닉네임과 역할이 모두 설정된 구성원은 건너뜁니다."
            let tool = "도구는 AutoApprove MCP 서버의 set_group_member_title(groupID, memberID, title, role)이고, Claude Code에서는 mcp__autoapprove__set_group_member_title입니다. 목록에 보이지 않으면 ToolSearch로 불러오세요."
            let rule = "구성원마다 지금 하는 일을 확인해 role에 맡은 일을 한 줄(120자 이내)로 적고, title에는 그 역할을 나타내는 3~20자 이름을 서로 겹치지 않게 적습니다. 이름과 역할을 정하는 것 말고 다른 작업은 하지 마세요."
            if let leader {
                requests.append((leader, "[AutoApprove 닉네임 요청] \(origin) 그룹 '\(group.name)'(groupID \(group.id.uuidString))의 아래 구성원 \(targets.count)명의 이름과 역할을 정해 설정해 주세요. \(rule) \(tool) 대상: " + targets.map(line).joined(separator: " / "), nil))
            } else {
                for member in targets {
                    requests.append((member.id, "[AutoApprove 닉네임 요청] \(origin) 그룹 '\(group.name)'(groupID \(group.id.uuidString))에서 이 세션(memberID \(member.id.uuidString))의 이름과 역할을 정해 설정해 주세요. \(rule) \(tool) 지금 정보: " + line(member), nil))
                }
            }
        }
        try box.transaction {
            for request in requests {
                if let scope = request.scope {
                    try box.enqueueNicknameRequest(group: group.id, recipient: request.recipient, scope: scope, text: request.text, replacesAll: everyone)
                } else {
                    _ = try box.insertMessage(id: nil, groupID: group.id, senderID: request.recipient, recipientID: request.recipient,
                                              kind: .notice, text: request.text, sourceKey: nil)
                }
            }
        }
        for member in targets { try store.set(key(member.id), String(Date().timeIntervalSince1970)) }
        log(AuditEvent(sessionID: "", summary: "세션 그룹 '\(group.name)' 닉네임 요청", outcome: "구성원 \(targets.count)명의 이름과 역할 정하기 요청",
                       source: "세션 그룹", tool: "set_group_member_title"))
        scheduleGroupMailboxDelivery()
        return requests.count
    }

    /// Native user edits share the group writer's per-session serialization.
    /// A failed edit stays in the sheet and must never be retried after Cancel.
    public func renameTerminalTab(_ original: AgentSession, title: String) async throws {
        let id = original.id
        func currentTab() -> AgentSession? {
            guard let current = sessions[id], current.canRenameTerminalTab,
                  current.pid == original.pid, current.started == original.started,
                  current.tty == original.tty, current.terminal == original.terminal,
                  current.agent == original.agent else { return nil }
            return current
        }
        guard let current = currentTab(), let host = ScreenHost(kind: current.terminal),
              let write = screenAdapters[host]?.setTabLabel else {
            throw AppError.message("원래 Terminal 또는 iTerm2 탭을 찾지 못했습니다. 목록에서 세션을 다시 선택해주세요.")
        }
        let label = try current.editedTabLabel(title)
        guard pendingTabLabels[id] == nil, !tabLabelChanges.contains(id) else {
            throw AppError.message("이 탭의 제목을 변경하는 중입니다. 잠시 후 다시 시도해주세요.")
        }
        let token = UUID()
        pendingTabLabels[id] = (token, { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.writeTabLabel(label, session: current, write: write)
        })
        guard let actual = try await applyPendingTabLabel(id, token: token, retryTransient: false),
              currentTab() != nil else {
            throw AppError.message("탭이나 제목 변경 요청이 바뀌었습니다. 현재 탭을 다시 확인해주세요.")
        }
        sessions[id]?.terminalTitle = actual
        publish()
    }

    private func writeTabLabel(_ label: TerminalTabLabel, session: AgentSession,
                               write: @escaping @Sendable (ScreenTarget, TerminalTabLabel) throws -> String) async throws -> String {
        let validate = nativeIdentity(session)
        let target = ScreenTarget(tty: session.tty, handle: session.screenHandle, jobPIDs: [session.pid],
                                  sourcePID: session.pid, sourceStarted: session.started)
        return try await Task.detached(priority: .utility) {
            guard try validate() else { throw AppError.message("원래 터미널 프로세스가 바뀌었습니다.") }
            let actual = try write(target, label)
            guard try validate(), actual == label.rendered else { throw AppError.message("원래 탭의 제목을 확인하지 못했습니다.") }
            return actual
        }.value
    }

    private func applyPendingTabLabel(_ id: String, token: UUID, retryTransient: Bool = true) async throws -> String? {
        guard let job = pendingTabLabels[id], job.token == token, tabLabelChanges.insert(id).inserted else { return nil }
        defer {
            tabLabelChanges.remove(id)
            if pendingTabLabels[id] != nil, tabLabelRetries[id] == nil {
                tabLabelRetries[id] = Task { [weak self] in
                    var delay: UInt64 = 1
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        guard let self, let latest = self.pendingTabLabels[id] else { break }
                        do { _ = try await self.applyPendingTabLabel(id, token: latest.token) }
                        catch {
                            self.log(AuditEvent(sessionID: id, summary: "그룹 탭 이름 적용", outcome: error.localizedDescription, source: "세션 그룹"), session: self.sessions[id])
                        }
                        if self.pendingTabLabels[id] == nil { break }
                        delay = min(15, delay * 2)
                    }
                    self?.tabLabelRetries.removeValue(forKey: id)
                }
            }
        }
        do {
            let result = try await job.write()
            guard pendingTabLabels[id]?.token == token else { return nil }
            pendingTabLabels.removeValue(forKey: id)
            return result
        } catch {
            if retryTransient, TerminalAppleEvents.isTransientReadFailure(error) || (error as? AutomationIPC.Failure) == .busy { return nil }
            if pendingTabLabels[id]?.token == token { pendingTabLabels.removeValue(forKey: id) }
            throw error
        }
    }

    private func setGroupMemberIdentity(groupID: UUID, memberID: UUID, nickname: String, role: String?) throws {
        let store = SessionGroupStore(directory: paths.directory)
        for _ in 0..<3 {
            let latest = try store.load()
            guard let gi = latest.firstIndex(where: { $0.id == groupID }),
                  let mi = latest[gi].members.firstIndex(where: { $0.id == memberID }) else {
                throw AppError.message("역할을 저장할 구성원을 찾지 못했습니다.")
            }
            var next = latest
            next[gi].members[mi].nickname = nickname
            if let role { next[gi].members[mi].role = role }
            guard latest != next else { return }
            do { try store.save(next, expected: latest); publish(); return } catch { continue }
        }
        throw AppError.message("그룹 정보가 계속 바뀌어 역할을 저장하지 못했습니다.")
    }

    public func queueSessionGroupMessage(groupID: UUID, senderID: UUID, recipientID: UUID,
                                         text: String, expectsReply: Bool) throws -> UUID {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body.count <= SessionGroupOrchestration.maximumTaskLength, !body.contains("\0") else {
            throw AppError.message("메시지를 1~4000자로 입력해주세요.")
        }
        guard !groupClearActive(groupID),
              let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              senderID != recipientID,
              let sender = group.members.first(where: { $0.id == senderID }), UUID(uuidString: sender.conversationID) != nil,
              let recipient = group.members.first(where: { $0.id == recipientID }), UUID(uuidString: recipient.conversationID) != nil else {
            throw AppError.message("현재 그룹의 서로 다른 두 대화를 선택해주세요.")
        }
        let message = try groupMailbox().enqueue(id: UUID(), groupID: groupID, senderID: senderID, recipientID: recipientID,
                                                 kind: expectsReply ? .question : .message, text: body)
        scheduleGroupMailboxDelivery()
        return message.id
    }

    public func queueSessionGroupReply(groupID: UUID, questionID: UUID, text: String) throws -> UUID {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body.count <= SessionGroupOrchestration.maximumTaskLength, !body.contains("\0") else {
            throw AppError.message("답변을 1~4000자로 입력해주세요.")
        }
        guard !groupClearActive(groupID),
              let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }) else {
            throw AppError.message("현재 그룹을 확인한 뒤 다시 시도해주세요.")
        }
        let box = try groupMailbox()
        guard let question = try box.message(questionID), question.kind == .question, question.groupID == groupID,
              question.lastResult != "superseded",
              group.members.contains(where: { $0.id == question.senderID }),
              group.members.contains(where: { $0.id == question.recipientID }) else {
            throw AppError.message("현재 그룹의 원래 질문과 구성원을 확인할 수 없습니다.")
        }
        let answer = try recordSessionGroupAnswer(box, questionID: questionID, messageID: UUID(), groupID: groupID,
                                                 senderID: question.recipientID, recipientID: question.senderID, body: body)
        scheduleGroupMailboxDelivery()
        return answer.id
    }

    func groupMessageMayInterrupt(_ live: SessionGroupLiveSession) -> Bool {
        guard live.session.agent == .codex else { return true }
        guard !live.providerIdentityAmbiguous, let home = live.providerHome,
              let thread = live.conversationID.flatMap(UUID.init(uuidString:)) else { return false }
        do {
            let goal = try CodexGoalTransport.readDatabase(home: home, threadID: thread.uuidString.lowercased())
            return goal == nil || goal?.status == .complete
        } catch { return false }
    }

    public func prioritizeSessionGroupReplies(groupID: UUID, memberID: UUID) async throws -> String {
        guard !remoteInputStopped, !snapshot.paused, !groupClearActive(groupID),
              let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              let member = group.members.first(where: { $0.id == memberID }),
              let conversation = UUID(uuidString: member.conversationID),
              let live = SessionGroupMatching.match(member, in: try await sessionGroupSessions()),
              live.conversationID.flatMap(UUID.init(uuidString:)) == conversation,
              let session = sessions[live.id], session.phase != .ended else {
            throw AppError.message("현재 그룹 구성원의 대화 연결과 AutoApprove 실행 상태를 확인해주세요.")
        }
        let box = try groupMailbox()
        let (request, fresh) = try box.requestPriorityReplies(group: groupID, member: memberID, conversation: conversation, senders: group.members.map(\.id))
        defer { scheduleGroupMailboxDelivery() }
        guard fresh else { return "이미 이 구성원에게 우선 회신을 요청했습니다." }
        guard (session.phase == .working || live.claudeRegisteredStatus == "busy"), groupMessageMayInterrupt(live) else {
            return "우선 회신을 예약했습니다. 입력할 수 있게 되면 오래된 질문부터 처리합니다."
        }
        do {
            let frame = try await remoteTerminal(sessionID: live.id, realtime: true, textOnly: true, requireFresh: true)
            guard !(await userInputHasPriority(live.id, backgroundOnly: true)), !session.pendingInTerminal, frame.inputReason == nil,
                  !RemoteMessageReadiness.hasMenu(frame.screen, agent: session.agent),
                  ActivityDetector.nonemptyTail(frame.screen).suffix(8).contains(where: {
                      $0.localizedCaseInsensitiveContains("esc to interrupt") || $0.localizedCaseInsensitiveContains("esc to cancel")
                  }) else { return "우선 회신을 예약했습니다. 현재 턴의 중단 키를 확인할 수 있어야 작업을 멈출 수 있습니다." }
            _ = try await remoteInput(["sessionID": live.id, "revision": frame.revision, "kind": "escape"], automaticAuthorization: {
                guard !self.snapshot.paused, !self.groupClearActive(groupID), self.groupMessageMayInterrupt(live),
                      let now = self.sessions[live.id], now.started == session.started, now.tty == session.tty,
                      ![.input, .approval, .ended].contains(now.phase), !now.pendingInTerminal,
                      !self.codexAccountInputHeld(live.id), !self.changingGoals.contains(live.id),
                      !self.nativeUserInputHasPriority(live.id),
                      try SessionGroupStore(directory: self.paths.directory).load().first(where: { $0.id == groupID })?.members.contains(member) == true,
                      try box.message(request.id)?.acknowledgedAt == nil,
                      try !box.pendingReplies(group: groupID, member: memberID, senders: group.members.map(\.id), limit: 1).isEmpty else {
                    throw AppError.message("대상 세션 또는 입력 상태가 바뀌었습니다.")
                }
            }, authorizationSource: "미응답 질문 우선 회신", backgroundOnly: true)
            return "작업 중단을 요청했습니다. 입력 대기가 확인되면 미응답 질문부터 처리합니다."
        } catch { return "우선 회신은 예약했습니다. 작업 중단을 확인하지 못했습니다. " + error.localizedDescription }
    }

    /// One operator-initiated terminal attempt using the original question and receipt ID.
    public func deliverSessionGroupQuestion(groupID: UUID, questionID: UUID) async throws {
        guard !snapshot.paused, !remoteInputStopped else {
            throw AppError.message("AutoApprove가 일시 정지되어 있습니다.")
        }
        guard activeGroupMailboxMessages.insert(questionID).inserted else {
            throw AppError.message("이 질문의 전달이 이미 진행 중입니다.")
        }
        defer { activeGroupMailboxMessages.remove(questionID) }

        let box = try groupMailbox()
        let observed = try await sessionGroupSessions()
        guard let question = try box.unansweredQuestion(questionID, in: groupID) else {
            throw AppError.message("현재 그룹에서 아직 답변되지 않은 질문을 찾을 수 없습니다.")
        }
        let retryAt = Date().addingTimeInterval(groupMailboxReminderInterval)
        try box.noteManualQuestionAttempt(questionID, result: "direct_attempting", retryAt: retryAt, starting: true)
        do {
            try await sendGroupMailboxNotice(question, observed: observed, manualQuestion: true)
        } catch {
            let result = (error as? RemoteHTTPError)?.diagnostics?["delivery"]
            if result == "not_started" {
                try box.noteManualQuestionAttempt(questionID, result: question.lastResult,
                                                  error: question.lastError, retryAt: question.nextAttemptAt)
                throw error
            }
            try box.noteManualQuestionAttempt(questionID, result: "direct_unknown", error: error.localizedDescription, retryAt: retryAt)
            throw AppError.message("터미널 제출을 확인하지 못했습니다. 대상 터미널을 확인해주세요.")
        }
        try box.noteManualQuestionAttempt(questionID, result: "direct_submitted", retryAt: retryAt)
    }

    private func recordSessionGroupAnswer(_ box: SessionGroupMailbox, questionID: UUID, messageID: UUID?,
                                          groupID: UUID, senderID: UUID, recipientID: UUID, body: String, fromRecipient: Bool = false, priority: SessionGroupMessage.Priority = .normal) throws -> SessionGroupMessage {
        let state = try groupOrchestration()
        let answer = try box.transaction {
            let message = try box.answer(questionID, id: messageID, group: groupID, sender: senderID, recipient: recipientID, text: body, priority: priority)
            if fromRecipient, let original = try box.message(questionID) { try box.confirmDelivery(original) }
            try box.reconcileWaits(assignments: state.assignments, group: groupID)
            return message
        }
        refreshGroupWaits()
        return answer
    }

    private static func mailboxPriority(_ object: JSONObject, key: String = "priority") throws -> SessionGroupMessage.Priority? {
        guard let raw = object[key] else { return nil }
        guard let name = raw as? String, let priority = SessionGroupMessage.Priority(rawValue: name) else {
            throw RemoteHTTPError(400, key + "는 urgent 또는 normal로 지정해주세요.")
        }
        return priority
    }

    func validateMessageQueue(_ group: UUID, revision: UUID?) throws {
        guard !clearingMessageGroups.contains(group), messageClearRevisions[group] == revision else {
            throw RemoteHTTPError(409, "메시지 큐가 비워졌습니다.", diagnostics: ["delivery": "not_started"])
        }
    }

    private func enqueueGroupMessage(_ object: JSONObject, groupID: UUID, memberID: UUID, text: String, kind: SessionGroupMessage.Kind) async throws -> JSONObject {
        let revision = messageClearRevisions[groupID]
        let priority = try Self.mailboxPriority(object) ?? .normal
        let includeReceiptText = try object["includeReceiptText"] == nil || GroupWaitRequest.flag(object, "includeReceiptText")
        let line = SessionGroupOrchestration.oneLine(text)
        guard !line.isEmpty, text.count <= SessionGroupOrchestration.maximumTaskLength, !text.contains("\0"),
              kind != .message || SessionGroupOrchestration.commandPrefix(line) == nil else {
            throw RemoteHTTPError(400, "메시지 내용은 1~\(SessionGroupOrchestration.maximumTaskLength)자로 지정해주세요. 일반 메시지는 명령 접두사로 시작할 수 없습니다.")
        }
        let requestedID = (object["messageID"] as? String).flatMap(UUID.init(uuidString:))
        guard object["messageID"] == nil || requestedID != nil else { throw RemoteHTTPError(400, "messageID는 UUID로 지정해주세요.") }
        let observed = try await sessionGroupSessions()
        let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
        guard object["supersedes"] == nil || attribution != "provided_conversation_id" else { throw RemoteHTTPError(403, "발신 세션을 확인하지 못했습니다.") }
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              let sender = group.members.first(where: { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }),
              UUID(uuidString: sender.conversationID) != nil, caller.conversationID.flatMap(UUID.init(uuidString:)) != nil,
              let recipient = group.members.first(where: { $0.id == memberID }), recipient.id != sender.id else {
            throw RemoteHTTPError(403, "확인된 현재 세션에서 같은 그룹의 다른 구성원에게만 보낼 수 있습니다.")
        }
        try validateMessageQueue(groupID, revision: revision)
        let box = try groupMailbox()
        let blocking = try GroupWaitRequest.flag(object, "blocksProgress")
        let reply = try GroupWaitRequest.uuid(object, "inReplyTo")
        guard !blocking || (kind == .question && requestedID != nil), reply == nil || kind == .reply else {
            throw RemoteHTTPError(400, "필수 질문에는 messageID를, 답변에는 원래 질문 ID를 지정해주세요.")
        }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var wait: GroupWaitRecord?
        let message: SessionGroupMessage
        if object["supersedes"] != nil {
            let ids = try Self.queueMessageIDs(object, key: "supersedes")
            guard kind == .message, let id = requestedID else { throw RemoteHTTPError(400, "대체 일반 메시지에는 새 messageID가 필요합니다.") }
            let key = "replacement:" + id.uuidString + ":" + ids.map(\.uuidString).sorted().joined(separator: ",")
            message = try box.transaction {
                try box.retireQueued(ids, group: groupID, sender: sender.id, recipient: memberID, replacement: id)
                let next = try box.insertMessage(id: id, groupID: groupID, senderID: sender.id, recipientID: memberID, kind: kind, text: body, sourceKey: key, priority: priority)
                guard (next.originalText ?? next.text) == body, next.id == id else { throw RemoteHTTPError(409, "같은 대체 요청의 본문이 바뀌었습니다.") }
                return next
            }
        } else if blocking, let id = requestedID {
            let state = try groupOrchestration()
            let request = try waitRequest(object, id: id, group: groupID, member: sender.id, question: id, box: box, state: state)
            message = try box.transaction {
                let m = try box.insertMessage(id: id, groupID: groupID, senderID: sender.id, recipientID: recipient.id, kind: .question, text: body, sourceKey: "decision:" + id.uuidString, priority: priority)
                guard m.text == body else { throw RemoteHTTPError(409, "같은 ID의 질문 내용이 다릅니다.") }
                wait = try box.registerWait(request, assignments: state.assignments)
                return m
            }
            refreshGroupWaits()
        } else if let reply {
            message = try recordSessionGroupAnswer(box, questionID: reply, messageID: requestedID, groupID: groupID,
                                                   senderID: sender.id, recipientID: recipient.id, body: body, fromRecipient: true, priority: priority)
        } else {
            message = try box.enqueue(id: requestedID, groupID: groupID, senderID: sender.id, recipientID: recipient.id, kind: kind, text: body, priority: priority)
        }
        scheduleGroupMailboxDelivery()
        let messageAtReturn = try box.message(message.id) ?? message
        var receipt = messageAtReturn.json
        if !includeReceiptText { receipt.removeValue(forKey: "text") }
        var output: JSONObject = ["accepted": true, "messageID": message.id.uuidString, "receipt": receipt,
                "deliveryObservedAt": InternetTimestamp.shared.string(from:Date()), "deliveryStage": messageAtReturn.acknowledgedAt == nil ? "accepted" : "acknowledged",
                "delivered": messageAtReturn.acknowledgedAt != nil, "transport": "local_mailbox", "networkRequired": false,
                "message": "로컬 수신함에 저장했습니다."]
        if let wait { output["wait"] = wait.json }
        return output
    }

    private func groupMailboxCaller(_ object: JSONObject, groupID: UUID, verified: Bool = false) async throws -> (SessionGroup, SessionGroupMember) {
        let observed = try await sessionGroupSessions()
        let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
        guard !verified || attribution != "provided_conversation_id" else { throw RemoteHTTPError(403, "발신 세션을 확인하지 못했습니다.") }
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              let member = group.members.first(where: { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }),
              UUID(uuidString: member.conversationID) != nil else { throw RemoteHTTPError(403, "현재 세션의 그룹 수신함만 조회하거나 수신 확인할 수 있습니다.") }
        return (group, member)
    }

    private func groupEvidenceTarget(_ object: JSONObject, groupID: UUID, memberID: UUID, workerControl: Bool = false, localGroup: SessionGroup? = nil) async throws -> (SessionGroup, SessionGroupMember, SessionGroupLiveSession?) {
        if let localGroup {
            guard clearingMessageGroups.contains(groupID), localGroup.id == groupID,
                  let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
                  group.sameMembership(as: localGroup), let member = group.members.first(where: { $0.id == memberID }) else { throw GroupJobProvider.stale() }
            let observed = try await readSessionGroupSessions(runtimeID: member.runtimeID, reconcile: false)
            return (group, member, SessionGroupMatching.match(member, in: observed))
        }
        let (group, _, target, live) = try await groupLeaderEvidence(object, groupID: groupID, memberID: memberID, workerControl: workerControl)
        return (group, target, live)
    }

    func groupLeaderEvidence(_ object: JSONObject, groupID: UUID, memberID: UUID, workerControl: Bool) async throws
        -> (SessionGroup, SessionGroupMember, SessionGroupMember, SessionGroupLiveSession?) {
        let observed = try await readSessionGroupSessions(reconcile: false)
        let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
        guard attribution != "provided_conversation_id",
              let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              let leader = group.members.first(where: { group.isLeader($0.id) && groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }),
              !workerControl || (group.isLeader(memberID) ? group.canDirect(leader.id, worker: memberID) : group.canManage(leader.id, member: memberID)),
              let target = group.members.first(where: { $0.id == memberID }) else {
            throw RemoteHTTPError(403, "현재 그룹의 그룹장 세션에서 같은 그룹의 구성원을 지정해주세요.")
        }
        return (group, leader, target, SessionGroupMatching.match(target, in: observed))
    }

    private static func queueMessageIDs(_ object: JSONObject, key: String) throws -> [UUID] {
        guard let strings = object[key] as? [String], (1...32).contains(strings.count) else { throw RemoteHTTPError(400, "메시지 ID를 1~32개 지정해주세요.") }
        let ids = strings.compactMap(UUID.init(uuidString:))
        guard ids.count == strings.count, Set(ids).count == ids.count else { throw RemoteHTTPError(400, "서로 다른 UUID를 지정해주세요.") }
        return ids
    }
    private func jobProvider(_ live:SessionGroupLiveSession) -> GroupJobProvider {
        live.session.agent == .claude ? ClaudeBackgroundJobs.provider : groupJobProvider
    }

    private func jobKey(_ group: UUID, _ member: UUID, _ live: SessionGroupLiveSession) -> String {
        [group.uuidString,member.uuidString,live.id,live.conversationID ?? ""].joined(separator:"/")
    }

    func currentJobEndpoint(_ live: SessionGroupLiveSession, group: SessionGroup, member: SessionGroupMember) -> Bool {
        guard let session = sessions[live.id], session.phase != .ended, session.tty == live.session.tty,
              let conversation = live.conversationID, conversation.lowercased() == member.conversationID.lowercased(),
              let groups = try? SessionGroupStore(directory: paths.directory).load(),
              groups.contains(where: { $0.id == group.id && $0.sameMembership(as:group) && $0.members.contains(member) }) else { return false }
        return true
    }

    func refreshBackgroundJobs(_ live: SessionGroupLiveSession, group: SessionGroup, member: SessionGroupMember) async throws -> [GroupBackgroundJob] {
        guard [.codex,.claude].contains(live.session.agent), let conversation = live.conversationID else { throw GroupJobProvider.stale() }
        let key = jobKey(group.id,member.id,live)
        let box = try groupMailbox()
        func stored() throws -> [GroupBackgroundJob] {
            try box.backgroundJobs(group:group.id,member:member.id,session:live.id,conversation:conversation)
        }
        guard jobReads.insert(key).inserted else { throw RemoteHTTPError(409,"백그라운드 작업을 조회 중입니다.") }
        defer { jobReads.remove(key) }
        let assignment = try groupOrchestration().current(groupID:group.id,workerMemberID:member.id)
        let since = assignment.flatMap { $0.workerSessionID == live.id && $0.workerConversationID?.lowercased() == conversation.lowercased() ? $0.sentAt : nil }
        let provider = live.session.agent == .claude ? ClaudeBackgroundJobs.provider(after:since) : jobProvider(live)
        let snapshot: GroupJobInventory
        do { snapshot = try await Task.detached(priority:.utility) { try provider.inventory(live,group.id,member.id) }.value }
        catch { jobSnapshots.removeValue(forKey:key); throw error }
        guard !Task.isCancelled, currentJobEndpoint(live,group:group,member:member) else { throw GroupJobProvider.stale() }
        let old = try stored().filter { $0.server == snapshot.server }
        let known = Set(old.map(\.id)), running = Set(snapshot.jobs.map(\.id))
        if live.session.agent == .claude {
            for job in snapshot.jobs where jobExitObservers.count < 128 && jobExitObservers[job.id] == nil {
                jobExitObservers[job.id] = BackgroundJobExitObservation(job:job)
            }
        }
        for var job in snapshot.jobs where !known.contains(job.id) {
            if live.session.agent == .codex, try groupOrchestration().current(groupID:group.id,workerMemberID:member.id) != nil {
                let target = job
                let evidence = try? await Task.detached(priority:.utility) { try provider.evidence(live,target) }.value
                if let turn = evidence?.turn { job.taskID = try backgroundTaskID(job,turn:turn) }
            }
            guard !Task.isCancelled, currentJobEndpoint(live,group:group,member:member) else { throw GroupJobProvider.stale() }
            try box.saveBackgroundJob(job)
        }
        for var job in old where job.finishedAt == nil && !running.contains(job.id) {
            let inspected = job
            let result = try? await Task.detached(priority:.utility) { try provider.evidence(live,inspected) }.value
            guard !Task.isCancelled, currentJobEndpoint(live,group:group,member:member) else { throw GroupJobProvider.stale() }
            if !snapshot.complete && result?.ended != true { continue }
            job.finishedAt = Date()
            let exited = jobExitObservers.removeValue(forKey:job.id)?.result() ?? result
            job.exitCode = exited?.exitCode
            if job.status == "stopping" { job.status = "stopped" }
            else { job.status = exited?.failed == true ? "failed" : "ended" }
            if let turn = result?.turn { job.taskID = try backgroundTaskID(job,turn:turn) }
            try box.saveBackgroundJob(job,event:job.status == "failed" ? "backgroundJobFailed" : "backgroundJobEnded")
        }
        jobSnapshots[key] = (snapshot.server,Date(),snapshot.jobs.count,snapshot.complete,running)
        return try stored().filter { $0.server == snapshot.server }
    }

    private func backgroundTaskID(_ job: GroupBackgroundJob, turn:String) throws -> UUID? {
        let tasks = try groupOrchestration().assignments.filter { $0.groupID == job.group && $0.workerMemberID == job.member &&
            $0.workerSessionID == job.session && $0.workerConversationID?.lowercased() == job.conversation }
        return try groupMailbox().backgroundAssignment(turn:turn,candidates:tasks)
    }

    func startBackgroundJobMonitor() {
        guard backgroundJobMonitor == nil else { return }
        backgroundJobMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(20)) } catch { return }
                guard let self else { return }
                guard let groups = try? SessionGroupStore(directory:self.paths.directory).load(), !groups.isEmpty,
                      let observed = try? await self.sessionGroupSessions() else { continue }
                for group in groups {
                    for member in group.members where [.codex,.claude].contains(member.agent) {
                        guard !Task.isCancelled else { return }
                        guard let live = SessionGroupMatching.match(member,in:observed) else { continue }
                        _ = try? await self.refreshBackgroundJobs(live,group:group,member:member)
                    }
                }
                self.jobSnapshots = self.jobSnapshots.filter { Date().timeIntervalSince($0.value.at) < 120 }
                let active = self.jobSnapshots.values.reduce(into:Set<String>()) { $0.formUnion($1.ids) }
                self.jobExitObservers = self.jobExitObservers.filter { active.contains($0.key) }
            }
        }
    }

    private func groupBackgroundAction(_ object: JSONObject, stop: Bool, localGroup: SessionGroup? = nil, authorizeStop: (@MainActor () throws -> Void)? = nil) async throws -> JSONObject {
        guard let gid = try GroupWaitRequest.uuid(object,"groupID") else { throw RemoteHTTPError(400,"그룹 ID가 필요합니다.") }
        let selected = try GroupWaitRequest.uuid(object,"memberID")
        let id = object["jobID"] as? String
        guard object["jobID"] == nil || (id?.count == 64 && id?.allSatisfy(\.isHexDigit) == true),
              (!stop && id == nil) || selected != nil && id != nil else { throw RemoteHTTPError(400,"개별 작업에는 구성원 ID와 조회한 작업 ID가 필요합니다.") }
        func leader() async throws -> SessionGroup {
            if let localGroup, let selected {
                return try await groupEvidenceTarget(object, groupID: gid, memberID: selected, localGroup: localGroup).0
            }
            let (group,caller) = try await groupMailboxCaller(object,groupID:gid,verified:true)
            guard group.isLeader(caller.id), !stop || selected.map({ group.canManage(caller.id, member: $0) }) == true else { throw RemoteHTTPError(403,"관리 권한이 있는 구성원의 백그라운드 작업을 지정해주세요.") }
            return group
        }
        let group = try await leader()
        if let selected, !group.members.contains(where:{ $0.id == selected }) { throw GroupJobProvider.stale() }
        let observed = try await readSessionGroupSessions(reconcile:false)
        func inspect(_ member:SessionGroupMember) async throws -> JSONObject {
            var row: JSONObject = ["memberID":member.id.uuidString,"name":member.nickname ?? member.title,"jobs":[],"canStop":false]
            guard let live = SessionGroupMatching.match(member,in:observed) else {
                if id != nil { throw GroupJobProvider.stale() }
                row["source"] = "disconnected"; return row
            }
            var jobs: [GroupBackgroundJob]?
            if [.codex,.claude].contains(live.session.agent) {
                do { jobs = try await refreshBackgroundJobs(live,group:group,member:member) }
                catch { if id != nil { throw error }; row["reason"] = error.localizedDescription }
            }
            if let jobs {
                if let id {
                    guard let conversation = live.conversationID,
                          var job = try groupMailbox().backgroundJobs(group:gid,member:member.id,session:live.id,conversation:conversation,id:id).first,
                          job.server == jobSnapshots[jobKey(gid,member.id,live)]?.server,
                          let (_,_,confirmed) = try? await groupEvidenceTarget(object,groupID:gid,memberID:member.id,localGroup:localGroup),
                          confirmed?.id == live.id, confirmed?.conversationID == live.conversationID else { throw GroupJobProvider.stale() }
                    let provider = jobProvider(live)
                    if stop {
                        guard !snapshot.paused, !remoteInputStopped, !groupClearActive(gid) else { throw RemoteHTTPError(409,"작업 중단이 일시정지되어 있습니다.") }
                        let box = try groupMailbox()
                        guard let current = try box.backgroundJobs(group:gid,member:member.id,session:live.id,conversation:job.conversation,id:id).first else { throw GroupJobProvider.stale() }
                        if current.status != "running" { return current.json }
                        guard jobStops.insert(id).inserted else { throw RemoteHTTPError(409,"이 작업의 중단 요청을 확인 중입니다.") }
                        defer { jobStops.remove(id) }
                        job = current; job.status = "stopping"
                        let reserved = job
                        let accepted: Bool
                        do {
                            accepted = try await Task.detached {
                                try await provider.stop(live,reserved) { @MainActor in
                                let authorized = try await leader()
                                let (_,_,endpoint) = try await self.groupEvidenceTarget(object,groupID:gid,memberID:member.id,localGroup:localGroup)
                                let fresh = try await self.readSessionGroupSessions(runtimeID:live.id,reconcile:false,useStatusCache:false).first
                                guard fresh?.conversationID?.lowercased() == reserved.conversation, fresh?.providerHome == live.providerHome,
                                      !self.snapshot.paused, !self.remoteInputStopped, !self.groupClearActive(gid), endpoint?.id == live.id,
                                      endpoint?.providerHome == live.providerHome, endpoint?.conversationID == live.conversationID,
                                      try box.backgroundJobs(group:gid,member:member.id,session:live.id,conversation:reserved.conversation,id:id).first?.status == "running" else { throw GroupJobProvider.stale() }
                                guard try SessionGroupStore(directory:self.paths.directory).load().first(where:{ $0.id == gid })?.sameMembership(as:authorized) == true else { throw GroupJobProvider.stale() }
                                try authorizeStop?()
                                try box.saveBackgroundJob(reserved)
                                }
                            }.value
                        } catch {
                            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started",
                               let latest = try box.backgroundJobs(group:gid,member:member.id,session:live.id,conversation:reserved.conversation,id:id).first,
                               latest.status == "stopping" { try box.saveBackgroundJob(current) }
                            throw error
                        }
                        if !accepted, var latest = try box.backgroundJobs(group:gid,member:member.id,session:live.id,conversation:job.conversation,id:id).first, latest.finishedAt == nil {
                            latest.status = "running"
                            try box.saveBackgroundJob(latest)
                        }
                        _ = try await refreshBackgroundJobs(live,group:group,member:member)
                        guard try await leader().sameMembership(as:group), let after = try box.backgroundJobs(group:gid,member:member.id,session:live.id,conversation:job.conversation,id:id).first else { throw GroupJobProvider.stale() }
                        return after.json
                    }
                    let target = job
                    let evidence = try? await Task.detached { try provider.evidence(live,target) }.value
                    guard try await leader().sameMembership(as:group) else { throw GroupJobProvider.stale() }
                    if let turn = evidence?.turn { job.taskID = try backgroundTaskID(job,turn:turn) ?? job.taskID }
                    var detail = job.json
                    detail["recentOutput"] = evidence?.output
                    if let code = evidence?.exitCode { detail["exitCode"] = code }
                    return detail
                }
                let inventory = jobSnapshots[jobKey(gid,member.id,live)]
                let visible = jobs.filter { inventory?.ids.contains($0.id) == true }
                row["jobs"] = visible.map(\.json)
                if inventory?.complete == true {
                    row["backgroundRunning"] = inventory?.count
                    row["source"] = "provider"
                } else {
                    let frame = try? await remoteTerminal(sessionID:live.id,realtime:true,textOnly:true)
                    let footer = frame.flatMap { $0.outputReason == nil ? ActivityDetector.backgroundCount($0.screen,agent:live.session.agent) : nil }
                    let identified = inventory?.count ?? 0
                    row["identifiedRunning"] = identified
                    row["backgroundRunning"] = footer.map { max($0,identified) } as Any? ?? (identified > 0 ? identified as Any : NSNull())
                    row["source"] = identified > 0 ? "verifiedProcesses" : footer == nil ? "unknown" : "countOnly"
                }
                 row["canStop"] = visible.contains(where: { $0.status == "running" })
            } else {
                if id != nil { throw GroupJobProvider.stale() }
                let frame = try? await remoteTerminal(sessionID:live.id,realtime:true,textOnly:true)
                let count = frame.flatMap { $0.outputReason == nil ? ActivityDetector.backgroundCount($0.screen,agent:live.session.agent) : nil }
                row["backgroundRunning"] = count as Any? ?? NSNull()
                row["source"] = count == nil ? "unknown" : "countOnly"
            }
            return row
        }
        if let selected, let member = group.members.first(where: { $0.id == selected }) {
            let row = try await inspect(member)
            guard try await leader().sameMembership(as:group) else { throw GroupJobProvider.stale() }
            return id == nil ? ["groupID":gid.uuidString,"members":[row]] : row
        }
        var members = [JSONObject](repeating:[:],count:group.members.count)
        try await withThrowingTaskGroup(of:(Int,JSONObject).self) { reads in
            var next = 0
            func schedule() {
                guard next < group.members.count else { return }
                let i = next, member = group.members[i]
                next += 1
                reads.addTask { (i,try await inspect(member)) }
            }
            for _ in 0..<min(4,group.members.count) { schedule() }
            while let (i,row) = try await reads.next() {
                members[i] = row
                schedule()
            }
        }
        guard try await leader().sameMembership(as:group) else { throw GroupJobProvider.stale() }
        return ["groupID":gid.uuidString,"members":members]
    }

    func backgroundDetails(group: UUID, member: UUID, live: SessionGroupLiveSession, screen: String?) throws -> (count: Int?, jobs: [GroupBackgroundJob], waiting: Bool) {
        let snapshot = jobSnapshots[jobKey(group,member,live)]
        let fresh = snapshot.flatMap { Date().timeIntervalSince($0.at) < 60 ? $0 : nil }
        var jobs: [GroupBackgroundJob] = []
        if let fresh, let conversation = live.conversationID, !fresh.ids.isEmpty {
            jobs = try groupMailbox().backgroundJobs(group:group,member:member,session:live.id,conversation:conversation).filter { fresh.ids.contains($0.id) }
        }
        let visible = screen.flatMap { ActivityDetector.backgroundCount($0,agent:live.session.agent) }
        let count = fresh?.complete == true ? fresh?.count : visible.map { max($0,jobs.count) } ?? (jobs.isEmpty ? nil : jobs.count)
        let waiting = live.session.agent == .claude && !live.session.pendingInTerminal && live.session.phase != .approval &&
            (count ?? 0) > 0 && screen.map { ActivityDetector.detect($0,agent:.claude).phase == .idle && Self.emptyGroupComposer($0,agent:.claude) } == true
        return (count,jobs,waiting)
    }

    func groupStatusScreen(_ session: AgentSession) -> GroupStatusScreen? {
        guard remoteCanRead(session) else { return nil }
        let since = max(Date().addingTimeInterval(-15), groupConversationStarts[session.id]?.since ?? .distantPast)
        var best = groupReadScreens[session.id]
        func consider(_ raw: String, _ at: Date) {
            if at >= since && at > (best?.observedAt ?? .distantPast) {
                best = GroupStatusScreen(raw: raw, observedAt: at)
            }
        }
        if let frame = remoteFrames[session.id]?.frame, frame.outputReason == nil { consider(frame.screen, frame.observedAt) }
        if let polled = remoteObservedScreens[session.id] { consider(polled.raw, polled.observedAt) }
        if let monitored = remoteMonitorFrames[session.id], let host = ScreenHost(kind: session.terminal),
           monitored.generation == remoteGeneration(session, host: host) { consider(monitored.raw, monitored.observedAt) }
        return best.flatMap { $0.observedAt >= since ? $0 : nil }
    }

    package func readGroupStatusBatch(_ targets: [AgentSession], host: ScreenHost) async {
        guard !targets.isEmpty, let adapter = screenAdapters[host] else { return }
        let epoch = observationEpoch
        guard let observation = try? await observeTerminalText(targets, host: host, adapter: adapter, source: .group),
              !Task.isCancelled, observationEpoch == epoch, !remoteInputStopped else { return }
        let rows = Dictionary(grouping: observation.snapshot.screens, by: \.tty)
        let owners = Dictionary(grouping: targets, by: \.tty)
        for target in targets {
            guard let observedAt = observation.dates[target.id], owners[target.tty]?.count == 1, let matches = rows[target.tty], matches.count == 1, let screen = matches.first,
                  let current = sessions[target.id], remoteCanRead(current), current.terminal == host.kind,
                  current.tty == target.tty, current.screenHandle == target.screenHandle,
                  (groupConversationStarts[target.id]?.since ?? .distantPast) <= observedAt,
                  (groupReadScreens[target.id]?.observedAt ?? .distantPast) < observedAt else { continue }
            let raw = String(screen.contents.suffix(8192))
            let activity = ActivityDetector.detect(raw, agent: current.agent)
            groupReadScreens[target.id] = GroupStatusScreen(raw: raw, observedAt: observedAt, activity: activity)
            if !sessions.values.contains(where: { $0.id != current.id && $0.tty == current.tty && $0.phase != .ended && $0.agent != .shell }) {
                recordScreenModel(raw, session: current, host: host, at: observedAt)
            }
        }
    }

    // A managed CLI may keep its rollout in the server process. While its new UUID is
    // pending, report only the operating phase of the original foreground terminal.
    private func groupStatusTerminal(_ member: SessionGroupMember, observed: [SessionGroupLiveSession]) -> SessionGroupLiveSession? {
        guard let runtime = member.runtimeID, let row = SessionGroupMatching.currentTerminal(member, in: observed),
              row.id == runtime, row.conversationID == nil, !row.providerIdentityAmbiguous,
              SessionGroupMatching.permitsIdentityRefresh(member, candidate: row, conversation: nil, live: observed),
              let process = records.first(where: { $0.pid == row.session.pid }), process.key == runtime,
              process.isForeground else { return nil }
        return row
    }

    func unverifiedTerminalPhase(_ member: SessionGroupMember, observed: [SessionGroupLiveSession]) -> SessionPhase? {
        guard let row = groupStatusTerminal(member, observed: observed), let session = sessions[row.id],
              let frame = groupStatusScreen(session) else { return nil }
        if let activity = frame.activity { return activity.phase }
        if frame.observedAt == screenObservedAt[row.id] { return session.phase }
        return ActivityDetector.detect(frame.raw, agent: member.agent).phase
    }

    private func refreshGroupStatusScreens(_ visibleGroups: [SessionGroup], observed: [SessionGroupLiveSession]) async {
        let ids = Set(visibleGroups.flatMap(\.members).compactMap {
            SessionGroupMatching.match($0, in: observed)?.id ?? groupStatusTerminal($0, observed: observed)?.id
        })
        let stale = ids.compactMap { sessions[$0] }.filter {
            remoteCanRead($0) && Date().timeIntervalSince(groupStatusScreen($0)?.observedAt ?? .distantPast) >= 10
        }
        async let terminal: Void = readGroupStatusBatch(stale.filter { $0.terminal == .terminal }, host: .terminal)
        async let iterm: Void = readGroupStatusBatch(stale.filter { $0.terminal == .iterm }, host: .iterm)
        let missing = stale.filter { $0.terminal != .terminal && $0.terminal != .iterm }.map(\.id)
        var iterator = missing.makeIterator()
        await withTaskGroup(of: Void.self) { reads in
            for _ in 0..<min(missing.count, 3) {
                if let id = iterator.next() { reads.addTask { _ = try? await self.remoteTerminal(sessionID: id, realtime: true, textOnly: true) } }
            }
            while await reads.next() != nil {
                if let id = iterator.next() { reads.addTask { _ = try? await self.remoteTerminal(sessionID: id, realtime: true, textOnly: true) } }
            }
        }
        _ = await (terminal, iterm)
    }

    private func refreshGroupStatusJobs(_ visibleGroups: [SessionGroup], observed: [SessionGroupLiveSession]) async {
        let native = visibleGroups.flatMap { group in
            group.members.compactMap { member -> (SessionGroup,SessionGroupMember,SessionGroupLiveSession)? in
                guard [.codex,.claude].contains(member.agent), let live = SessionGroupMatching.match(member,in:observed),
                      Date().timeIntervalSince(jobSnapshots[jobKey(group.id,member.id,live)]?.at ?? .distantPast) > 20 else { return nil }
                return (group,member,live)
            }
        }
        var jobs = native.makeIterator()
        await withTaskGroup(of:Void.self) { reads in
            func schedule() {
                guard let (group,member,live) = jobs.next() else { return }
                reads.addTask { _ = try? await self.refreshBackgroundJobs(live,group:group,member:member) }
            }
            for _ in 0..<min(native.count,4) { schedule() }
            while await reads.next() != nil { schedule() }
        }
    }

    private func groupApprovalRouting(group: SessionGroup, member: SessionGroupMember, session: AgentSession?,
                                      frame: GroupStatusScreen?, task: SessionGroupAssignment?) throws -> JSONObject {
        var route: JSONObject = ["state": "local"]
        func local(_ reason: String) -> JSONObject { route.merging(["reason": reason]) { _, new in new } }
        guard let session else { return local("승인창이 열린 터미널과 그룹원의 대화를 연결하지 못했습니다. 원본에서 확인해주세요.") }
        route["requestID"] = session.pendingRequestID
        route["taskID"] = task?.id.uuidString
        if let frame { route["observedAt"] = InternetTimestamp.shared.string(from: frame.observedAt) }
        guard !snapshot.paused, !remoteInputStopped else { return local("자동화가 일시정지되어 있습니다.") }
        if let risk = session.systemCommandRisk, !risk.allowsGroupDeletionReview { return local(risk.detail) }
        guard !hasOSPermissionWait(session.id), systemSafetyStates[session.id]?.notice.isPending != true else {
            return local("시스템 권한 요청은 Mac에서 직접 확인해주세요.")
        }
        guard let task, task.status == .working, task.isDelivered, task.workerSessionID == session.id,
              group.canDirect(task.parentMemberID, worker: member.id), pendingClear(groupID: group.id, memberID: member.id)?.phase != "issued" else {
            return local("이 승인 요청에 연결된 진행 중인 그룹 배정을 확인할 수 없습니다.")
        }
        guard let frame, frame.observedAt >= task.sentAt else { return local("현재 승인창의 내용을 확인할 수 없습니다. 원본 터미널에서 확인해주세요.") }
        guard let choice = delegablePermission(session, task: task, screen: frame.raw) else {
            if let risk = session.systemCommandRisk { return local(risk.detail) }
            return local("현재 화면에서 이전 출력과 승인 본문·선택지의 경계를 검증할 수 없습니다. 원본 터미널에서 확인해주세요.")
        }
        route["requestID"] = choice.id
        route["questionID"] = choice.id
        if let receipt = savedReply("terminalChoice:\(session.id):\(choice.terminalID)"), !receipt.canRetry {
            route["state"] = "responseRecorded"
            route["reason"] = receipt.message
        } else if let question = task.question, question.isPermission, question.matches(choice), let source = task.questionSource,
                  let message = try groupMailbox().message(sourceKey: source), !message.inboxDeleted,
                  message.groupID == group.id, message.senderID == member.id, message.recipientID == task.parentMemberID,
                  message.lastResult != "superseded", !message.isExpired {
            route["state"] = "delegated"
            route["messageID"] = message.id.uuidString
            route["observedAt"] = InternetTimestamp.shared.string(from: question.seenAt)
        } else {
            route["state"] = "pending"
            route["reason"] = "현재 승인 요청이 그룹장 수신함에 등록되지 않았습니다."
        }
        return route
    }

    private func groupOverview(_ group: SessionGroup, observed: [SessionGroupLiveSession], models: [String: SessionGroupModelSettings], state: SessionGroupOrchestration) throws -> JSONObject {
        let inbox = try groupMailbox().inboxOperations(groupID: group.id)
        let formatter = InternetTimestamp.shared
        let rows: [JSONObject] = try group.treeOrder.map { entry in
            let member = entry.member
            let live = SessionGroupMatching.match(member, in: observed).flatMap { observed -> SessionGroupLiveSession? in
                guard let current = sessions[observed.id], current.phase != .ended,
                      current.codexApprovalBinding?.threadID == observed.session.codexApprovalBinding?.threadID else { return nil }
                var row = observed
                row.session = current
                return row
            }
            let task = state.current(groupID: group.id, workerMemberID: member.id)
            let frame = live.flatMap { groupStatusScreen($0.session) }
            let connectionState = live != nil ? "verified" : SessionGroupMatching.connection(member, in: observed) != nil ? "identity_unverified" : "disconnected"
            var row: JSONObject = ["id": member.id.uuidString, "name": member.nickname ?? member.title, "composer": "unknown", "connectionState": connectionState,
                "phase": live.map { groupDisplayPhase($0.session, observation: $0).rawValue } ?? connectionState,
                "queued": inbox[member.id]?.queuedCount ?? 0, "unacknowledged": inbox[member.id]?.unacknowledgedCount ?? 0]
            if live == nil, let phase = unverifiedTerminalPhase(member, observed: observed) {
                row["phase"] = phase.rawValue
                row["terminalPhase"] = phase.rawValue
            }
            if let report = state.assignments.filter({ $0.groupID == group.id && $0.workerMemberID == member.id && $0.completedAt != nil && $0.summary != nil })
                .max(by:{ $0.completedAt! < $1.completedAt! }), let summary = report.summary, let date = report.completedAt {
                let text = String(SessionGroupOrchestration.oneLine(summary).prefix(180))
                let sameConversation = live?.conversationID.flatMap(UUID.init(uuidString:)).map { $0 == report.workerConversationID.flatMap(UUID.init(uuidString:)) } == true
                let current = report.id == task?.id && sameConversation
                row["lastReportTaskID"] = report.id.uuidString
                row["lastReportAt"] = formatter.string(from:date)
                row["lastReportScope"] = current ? "currentTask" : "history"
                row[current ? "lastReport" : "previousReport"] = text
            }
            let queued = (state.queue ?? []).filter { $0.assignment.groupID == group.id && $0.assignment.workerMemberID == member.id }
            row["queuedTaskCount"] = queued.count
            row["taskQueue"] = queued.prefix(3).map { item -> JSONObject in
                var value: JSONObject = ["id":item.assignment.id.uuidString, "title":String(item.assignment.task.prefix(72)),
                    "state":item.waitingForClear != nil ? "waitingForClear" : item.hold ?? "waiting"]
                value["afterTaskID"] = item.after?.uuidString
                value["clearRequestID"] = item.waitingForClear?.uuidString
                value["detail"] = item.hold
                return value
            }
            row["backgroundRunning"] = NSNull()
            row["canAcceptTask"] = NSNull()
            if let live {
                let details = try backgroundDetails(group:group.id,member:member.id,live:live,screen:frame?.raw)
                row["backgroundRunning"] = details.count as Any? ?? NSNull()
                row["backgroundIdentified"] = details.jobs.count
                if details.waiting {
                    row["phase"] = "waitingOnBackground"
                    row["backgroundJobs"] = details.jobs.prefix(3).map { job in
                        var brief: JSONObject = ["command":job.command,"jobID":job.id]
                        if let start = job.startedAt { brief["elapsedSeconds"] = max(0,Int(Date().timeIntervalSince(start))) }
                        return brief
                    }
                }
                if let frame {
                    let agent = live.session.agent
                    let activity = ActivityDetector.detect(frame.raw,agent:agent)
                    row["canAcceptTask"] = !snapshot.paused && assignmentHold(groupID: group.id, member: member, task: task) == nil && !live.session.pendingInTerminal &&
                        ![SessionPhase.approval,.ended].contains(live.session.phase) &&
                        (live.claudeRegisteredStatus.map(ClaudeSessionRegistration.acceptsPrompt) ?? true) &&
                        (activity.phase == .idle || agent == .agy && live.session.phase == .idle) &&
                        Self.emptyGroupComposer(frame.raw,agent:agent) && !RemoteMessageReadiness.hasMenu(frame.raw,agent:agent)
                }
            } else { row["canAcceptTask"] = false }
            if clearForAssignment(groupID: group.id, member: member) != nil {
                row["canAcceptTask"] = true
                row["taskDelivery"] = "afterClear"
            }
            row["model"] = live.flatMap { models[$0.id]?.model }
            row["reasoningEffort"] = live.flatMap { models[$0.id]?.reasoningEffort }
            row["lastActivity"] = live.map { formatter.string(from: $0.session.lastActivity) }
            row["deliveryHold"] = inbox[member.id]?.lastDeliveryFailure.map { String($0.prefix(160)) }
            if let task {
                row["assignedBy"] = task.parentMemberID.uuidString
                row["assignedAt"] = formatter.string(from:task.sentAt)
                row["closedWithoutReport"] = task.closedWithoutReport == true
                row["taskID"] = task.id.uuidString
                row["assignmentStatus"] = task.status.rawValue
                row["taskStatus"] = task.status == .working && row["phase"] as? String == "waitingOnBackground" ? "waitingOnBackground" : task.status.rawValue
                row["taskTitle"] = String(SessionGroupOrchestration.oneLine(task.task).prefix(72))
                row["workScope"] = task.workScope
            }
            if let live, let frame {
                let screen = frame.raw, agent = live.session.agent
                let empty = Self.emptyGroupComposer(screen, agent: agent)
                let reason = Self.composerHoldReason(screen, agent: agent, inputReason: nil)
                row["composer"] = empty ? "empty" : reason == "입력창에 작성 중인 글이 있음" ? "draft" :
                    RemoteMessageReadiness.hasMenu(screen, agent: agent) ? "menu" : "unknown"
                row["backgroundOnly"] = empty && (row["backgroundRunning"] as? Int ?? 0) > 0 && ActivityDetector.detect(screen,agent:agent).phase == .idle
                row["screenAt"] = formatter.string(from: frame.observedAt)
                let lines = ActivityDetector.nonemptyTail(screen)
                if let prompt = lines.lastIndex(where: { $0.hasPrefix("❯") || $0.hasPrefix("›") || $0.hasPrefix(">") }) {
                    let footer = lines.suffix(from: prompt + 1).suffix(5).joined(separator: " ")
                    for (field, pattern) in Self.footerPercentages {
                        if let match = pattern.firstMatch(in: footer, range: NSRange(location: 0, length: footer.utf16.count)),
                           let digits = Range(match.range(at: 1), in: footer),
                           let value = Int(footer[digits]), value <= 100 { row[field] = value }
                    }
                }
            }
            if row["phase"] as? String == SessionPhase.approval.rawValue {
                row["approvalRouting"] = try groupApprovalRouting(group: group, member: member, session: live?.session, frame: frame, task: task)
            }
            return row
        }
        return ["id": group.id.uuidString, "name": group.name, "members": rows]
    }

    nonisolated package static func emptyGroupComposer(_ screen: String, agent: AgentKind) -> Bool {
        switch agent {
        case .agy: return AgyComposerReadiness.isEmpty(screen)
        case .claude: return ClaudeComposerReadiness.isEmpty(screen)
        case .codex: return CodexStatusIdentity.canQuery(screen)
        default: return false
        }
    }

    static func groupComposerIdle(_ frame: RemoteTerminalFrame, agent: AgentKind, forSettings: Bool = false) -> Bool {
        guard frame.inputReason == nil, frame.outputReason == nil else { return false }
        if forSettings, agent == .claude { return ClaudeComposerReadiness.acceptsSetting(frame.screen) }
        return !RemoteMessageReadiness.hasMenu(frame.screen, agent: agent)
            && !(agent == .agy && ActivityDetector.nonemptyTail(frame.screen).suffix(6).joined(separator:" ").range(of:#"(?i)esc(?:ape)? to (?:cancel|interrupt|stop)"#,options:.regularExpression) != nil)
            && ActivityDetector.detect(frame.screen, agent: agent).phase != .working
            && (forSettings && agent == .agy ? LiveSessionSetting.emptyAgyComposer(frame.screen) : emptyGroupComposer(frame.screen, agent: agent))
    }

    private static func taskOwnershipConflict(_ task: SessionGroupAssignment) -> RemoteHTTPError {
        let title = String(SessionGroupOrchestration.oneLine(task.task).prefix(96))
        let date = InternetTimestamp.shared.string(from:task.sentAt)
        return RemoteHTTPError(409,"다른 상위 세션이 지시한 작업이 진행 중입니다. \(title) (\(date), 구성원 \(task.parentMemberID.uuidString))",
            diagnostics:["delivery":"not_started","taskID":task.id.uuidString,"assignedBy":task.parentMemberID.uuidString,"assignedAt":date,"taskTitle":title])
    }

    private static func groupGoalAction(_ object: JSONObject) -> String? {
        guard let action = object["action"] as? String else { return nil }
        switch action {
        case "delete": return "clear"
        case "stop": return "pause"
        case "create","set","edit","pause","resume","clear": return action
        default: return nil
        }
    }

    private func validateGoalAssignment(_ object: JSONObject, group: SessionGroup, member: UUID, leader: UUID, thread: String) throws {
        let requested = try GroupWaitRequest.uuid(object,"taskID")
        let task = try groupOrchestration().current(groupID:group.id,workerMemberID:member)
        if let task, task.status == .working, task.parentMemberID != leader {
            guard !group.isLeader(task.parentMemberID), group.goalReviewLeaders(for: member).contains(leader),
                  group.reaches(leader, member: task.parentMemberID), group.reaches(task.parentMemberID, member: member) else {
                throw Self.taskOwnershipConflict(task)
            }
        }
        if let requested {
            guard let task, task.id == requested, task.status == .working, task.workerConversationID == thread else {
                throw RemoteHTTPError(409,"지정한 작업과 현재 대화의 배정을 다시 확인해주세요.")
            }
        }
    }

    private func terminalGroupGoal(_ object: JSONObject, modifying: Bool, group: SessionGroup, leader: SessionGroupMember,
                                   member: SessionGroupMember, live: SessionGroupLiveSession) async throws -> JSONObject {
        guard let thread = live.conversationID, UUID(uuidString:thread) != nil, currentJobEndpoint(live,group:group,member:member),
              let session = sessions[live.id] else { throw GroupJobProvider.stale() }
        let key = "terminalGoalRequest:" + member.agent.rawValue + ":" + (live.providerHome ?? "") + ":" + thread
        let previous = store.value(key) ?? ""
        let receipt = previous.isEmpty ? nil : try JSONDecoder().decode(TerminalGroupGoal.self,from:Data(previous.utf8))
        let reader = groupTranscriptReader
        func evidence() async -> ClaudeGroupGoalEvidence? {
            guard member.agent == .claude else { return nil }
            return await Task.detached(priority:.utility) { reader.claudeGoal(live) }.value
        }
        func details(_ native: ClaudeGroupGoalEvidence?, _ request: TerminalGroupGoal?) throws -> JSONObject {
            var result: JSONObject = ["groupID":group.id.uuidString,"memberID":member.id.uuidString,"threadID":thread,
                "goalRevision":[session.id,native?.revision ?? "unknown",request?.revision ?? "none"].joined(separator:"/"),
                "controlAvailable":remoteCanRead(session),"source":native == nil ? "unobserved" : "claudeTranscript",
                "goalStatus":native.map { $0.objective == nil ? "none" : "active" } ?? "unknown"]
            result["goal"] = native?.objective.map { ["objective":$0,"status":"active"] } as Any? ?? NSNull()
            result["lastRequest"] = try request.map { try JSONSerialization.jsonObject(with:JSONEncoder().encode($0)) } ?? NSNull()
            return result
        }
        let observed = await evidence()
        func validate() throws {
            guard let latest = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == group.id }),
                  latest.sameMembership(as: group), latest.canManageGoal(leader.id, member: member.id), !groupClearActive(group.id) else {
                throw GroupJobProvider.stale()
            }
            guard currentJobEndpoint(live,group:group,member:member),
                  !modifying || (!snapshot.paused && !remoteInputStopped && sessions[live.id]?.pendingInTerminal == false && !automaticInputBusy(live.id)) else {
                throw GroupJobProvider.stale()
            }
        }
        try validate()
        let state = try details(observed,receipt)
        guard modifying else { return state }
        guard let action = Self.groupGoalAction(object), object["threadID"] as? String == thread,
              object["goalRevision"] as? String == state["goalRevision"] as? String,
              !snapshot.paused, !remoteInputStopped, !automaticInputBusy(session.id), !sendingMessages.contains(session.id),
              !groupWorkerActions.contains(session.id), !groupClearActive(group.id),
              !(await userInputHasPriority(session.id,backgroundOnly:true)), groupWorkerActions.insert(session.id).inserted else {
            throw RemoteHTTPError(409,"원래 대화와 최신 goalRevision, 진행 중인 입력을 다시 확인해주세요.")
        }
        defer { groupWorkerActions.remove(session.id) }
        if action == "create", observed?.revision == nil || observed?.objective != nil {
            throw RemoteHTTPError(409,"기존 Goal이 있거나 상태를 확인할 수 없습니다. 교체하려면 set을 사용하세요.")
        }
        if action == "edit", let observed, observed.objective == nil { throw RemoteHTTPError(409,"수정할 Goal이 없습니다. set을 사용하세요.") }
        let supplied = (object["objective"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines)
        let objective: String?
        switch action {
        case "pause":
            objective = observed?.objective ?? supplied ?? receipt?.objective
        case "clear":
            guard supplied == nil else { throw RemoteHTTPError(400,"해제에는 objective가 필요하지 않습니다.") }
            objective = nil
        case "resume":
            guard observed?.objective == nil else { throw RemoteHTTPError(409,"이미 활성 Goal이 있습니다.") }
            objective = supplied ?? (receipt?.action == "pause" ? receipt?.objective : nil)
        default:
            objective = supplied
        }
        if ["create","set","edit","resume"].contains(action) { try validateGoalAssignment(object,group:group,member:member.id,leader:leader.id,thread:thread) }
        let line = try TerminalGroupGoal.command(agent:member.agent,action:action,objective:objective)
        if action == "pause", let objective { _ = try TerminalGroupGoal.command(agent:member.agent,action:"resume",objective:objective) }
        func revalidate() async throws {
            let (currentGroup,latest,bound) = try await groupEvidenceTarget(object,groupID:group.id,memberID:member.id)
            guard currentGroup.canDirect(leader.id, worker: member.id), latest == member, bound?.id == live.id, bound?.conversationID == thread, bound?.providerHome == live.providerHome,
                  !snapshot.paused, !remoteInputStopped, !automaticInputBusy(session.id), sessions[session.id]?.pendingInTerminal == false,
                  (store.value(key) ?? "") == previous, (await evidence())?.revision == observed?.revision else { throw GroupJobProvider.stale() }
            if member.agent == .agy {
                let locks = try? await Task.detached(priority:.utility) { try ProcessOpenFiles.agyConversations(pid:session.pid,started:session.started) }.value
                guard locks == Set([thread]) || (locks == nil && agyEvents[live.id]?.conversationId == thread) else { throw GroupJobProvider.stale() }
            }
            try validate()
        }
        var frame = try await remoteTerminal(sessionID:session.id,realtime:true,textOnly:true, requireFresh: true)
        if ["pause","clear"].contains(action), frame.inputReason == nil, frame.outputReason == nil,
           !RemoteMessageReadiness.hasMenu(frame.screen,agent:member.agent), frame.keys.contains("escape"),
           ActivityDetector.detect(frame.screen,agent:member.agent).phase == .working ||
           (member.agent == .agy && ActivityDetector.nonemptyTail(frame.screen).suffix(6).joined(separator:" ").range(of:#"(?i)esc(?:ape)? to (?:cancel|interrupt|stop)"#,options:.regularExpression) != nil) {
            try await revalidate()
            guard !(await nativeUserInputHasPriority(session.id,backgroundOnly:true)) else { throw GroupJobProvider.stale() }
            var input: JSONObject = ["sessionID":session.id,"revision":frame.revision,"kind":"escape"]
            if let stream = frame.streamID { input["relay"] = true; input["streamID"] = stream }
            _ = try await remoteInput(input,automaticAuthorization:validate,authorizationSource:"그룹장 Goal 중지",backgroundOnly:true)
            for _ in 0..<12 {
                try await Task.sleep(for:.milliseconds(200))
                frame = try await remoteTerminal(sessionID:session.id,realtime:true,textOnly:true, requireFresh: true)
                if Self.groupComposerIdle(frame,agent:member.agent) { break }
            }
        }
        guard Self.groupComposerIdle(frame,agent:member.agent) else {
            throw RemoteHTTPError(409,"원본 CLI 입력창이 비거나 진행 중인 턴이 중지될 때 다시 시도해주세요.")
        }
        try await revalidate()
        guard !(await nativeUserInputHasPriority(session.id,backgroundOnly:true)) else { throw GroupJobProvider.stale() }
        var request = TerminalGroupGoal(action:action,objective:objective,delivery:"unknown")
        func saveRequest() throws { try store.set(key,String(decoding:try JSONEncoder().encode(request),as:UTF8.self)) }
        try saveRequest()
        do {
            if frame.keys.contains("submit") || frame.keys.contains("message") {
                var input: JSONObject = ["sessionID":session.id,"revision":frame.revision,"kind":"submit","text":line]
                if !frame.keys.contains("submit"), let stream = frame.streamID {
                    input["kind"] = "message"; input["relay"] = true; input["streamID"] = stream
                }
                _ = try await remoteInput(input,automaticAuthorization:validate,authorizationSource:"그룹장 Goal 관리",backgroundOnly:true,callerConfirmsCommand:member.agent == .claude)
            } else {
                try await sendGroupLine(session,text:line,groupTarget:live) {
                    try validate()
                    let fresh = try await self.remoteTerminal(sessionID:session.id,realtime:true,textOnly:true, requireFresh: true)
                    guard Self.groupComposerIdle(fresh,agent:member.agent) else { throw GroupJobProvider.stale() }
                    return fresh.screen
                }
            }
        } catch {
            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" { try store.set(key,previous) }
            throw error
        }
        request.delivery = member.agent == .agy && line.hasPrefix("/") ? "confirmed" : "submitted"
        try saveRequest()
        var latest = await evidence()
        if member.agent == .claude {
            for _ in 0..<6 {
                if let latest, latest.revision != observed?.revision,
                   latest.objective == (["pause","clear"].contains(action) ? nil : objective) {
                    request.delivery = "confirmed"
                    try saveRequest()
                    break
                }
                try await Task.sleep(for:.milliseconds(150))
                latest = await evidence()
            }
        }
        if member.agent == .claude, line.hasPrefix("/"), request.delivery != "confirmed" {
            request.delivery = "unknown"; try saveRequest()
            throw RemoteHTTPError(409, "Claude에서 Goal 명령의 실행 결과를 확인하지 못했습니다.", diagnostics: ["delivery": "unknown", "execution": "unconfirmed"])
        }
        log(AuditEvent(sessionID:session.id,summary:"그룹 Goal " + action,outcome:request.delivery,source:"세션 그룹",tool:"manage_group_member_goal",request:leader.id.uuidString))
        return try details(latest,request)
    }

    private func groupMemberGoal(_ object: JSONObject, modifying: Bool) async throws -> JSONObject {
        guard let gid = try GroupWaitRequest.uuid(object, "groupID"), let mid = try GroupWaitRequest.uuid(object, "memberID") else {
            throw RemoteHTTPError(400, "그룹과 구성원 ID를 지정해주세요.")
        }
        let (group, leader) = try await groupMailboxCaller(object, groupID: gid, verified: true)
        guard group.canManageGoal(leader.id, member: mid) else {
            throw RemoteHTTPError(403, "담당 그룹장만 이 구성원의 Goal을 관리할 수 있습니다.")
        }
        let (_, member, endpoint) = try await groupEvidenceTarget(object, groupID: gid, memberID: mid)
        guard let endpoint, let thread = endpoint.conversationID, let session = sessions[endpoint.id] else { throw GroupJobProvider.stale() }
        if member.agent == .claude || member.agent == .agy {
            return try await terminalGroupGoal(object, modifying:modifying, group:group, leader:leader, member:member, live:endpoint)
        }
        guard member.agent == .codex else { throw RemoteHTTPError(400, "Goal을 지원하는 CLI 구성원을 선택해주세요.") }
        let target = try await codexGoalTarget(session, threadID: thread)
        guard target.home == endpoint.providerHome else { throw GroupJobProvider.stale() }
        let key = "groupGoal:" + gid.uuidString + ":" + mid.uuidString + ":" + thread
        let current = try await codexGoals.read(target, session.cwd)
        func details(_ goal: CodexGoal?) throws -> JSONObject {
            let owned = goal?.instanceID.map { store.value(key) == $0 } ?? false
            var result: JSONObject = ["groupID":gid.uuidString, "memberID":mid.uuidString, "threadID":thread,
                "goalRevision":goal?.revision ?? "none", "groupOwned":owned, "controlAvailable":target.queueAvailable]
            result["goal"] = try goal.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } ?? NSNull()
            return result
        }
        let (confirmedGroup, confirmedMember, confirmedEndpoint) = try await groupEvidenceTarget(object, groupID: gid, memberID: mid)
        guard confirmedGroup.canManageGoal(leader.id, member: mid),
              confirmedGroup.sameMembership(as: group), confirmedMember == member,
              confirmedEndpoint?.id == endpoint.id, confirmedEndpoint?.conversationID == thread,
              confirmedEndpoint?.providerHome == target.home else { throw GroupJobProvider.stale() }
        if modifying {
            let held = await userInputHasPriority(session.id, backgroundOnly: session.terminal == .terminal)
            guard currentJobEndpoint(endpoint, group: confirmedGroup, member: confirmedMember) else { throw GroupJobProvider.stale() }
            guard !held else {
                throw RemoteHTTPError(409, "대상 세션의 입력이 끝난 뒤 Goal 변경을 다시 요청해주세요.", diagnostics: ["delivery":"not_started"])
            }
        }
        try validateCodexQueueSession(session, threadID: thread)
        guard modifying else { return try details(current) }
        guard let action = Self.groupGoalAction(object),
              object["threadID"] as? String == thread, object["goalRevision"] as? String == (current?.revision ?? "none"),
              target.queueAvailable else { throw RemoteHTTPError(409, "제어 서버와 현재 threadID·goalRevision·action을 확인해주세요.") }
        guard current == nil ? ["create","set"].contains(action) : action != "create" && current?.instanceID != nil else {
            throw RemoteHTTPError(409, "현재 Goal의 존재 여부와 식별자를 다시 확인해주세요.")
        }
        let objective: String?
        if ["create","set","edit"].contains(action) {
            try validateGoalAssignment(object, group:group, member:mid, leader:leader.id, thread:thread)
            guard let text = (object["objective"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),
                  !text.isEmpty, text.count <= SessionGroupOrchestration.maximumTaskLength, !text.contains("\0"),
                  SessionGroupOrchestration.commandPrefix(text) == nil else { throw RemoteHTTPError(400,"목표 설명을 확인해주세요.") }
            objective = text
        } else {
            guard object["objective"] == nil, action == "clear" || (action == "pause" ? current?.status == .active : current?.canResume == true) else {
                throw RemoteHTTPError(409, "현재 Goal 상태에서 실행할 수 없는 변경입니다.")
            }
            objective = nil
        }
        let threadKey = target.home + "\0" + thread
        guard !snapshot.paused, !remoteInputStopped, !automaticInputBusy(session.id),
              !groupWorkerActions.contains(session.id), !changingGoalThreads.contains(threadKey), !changingGoals.contains(session.id),
              !groupClearActive(gid) else {
            throw RemoteHTTPError(409, "자동화 일시 중지 또는 진행 중인 작업으로 Goal 변경을 시작하지 못했습니다.", diagnostics: ["delivery":"not_started"])
        }
        changingGoals.insert(session.id)
        changingGoalThreads.insert(threadKey)
        groupWorkerActions.insert(session.id)
        defer {
            changingGoals.remove(session.id)
            changingGoalThreads.remove(threadKey)
            groupWorkerActions.remove(session.id)
        }
        if action == "clear", let current {
            try setManualGoalHold(session.id,String(decoding:try JSONEncoder().encode(ManualGoalHold(goal:current,action:"cancel")),as:UTF8.self))
            cancelCapacityResume(session.id)
            cancelCodexProgressCheck(session.id)
            _ = try await codexGoals.change(target,session.cwd,current,.cancel)
            guard try await codexGoals.read(target,session.cwd) == nil else { throw RemoteHTTPError(409,"Goal 해제 결과를 다시 조회해주세요.") }
            try store.set(key,"")
            log(AuditEvent(sessionID:session.id,summary:"그룹 Goal 해제",outcome:"Goal 해제 확인",source:"세션 그룹",tool:"manage_group_member_goal",request:leader.id.uuidString))
            return try details(nil)
        }
        let status: CodexGoal.Status? = action == "edit" || (action == "set" && current != nil) ? nil : action == "pause" ? .paused : .active
        let updated = try await CodexGoalTransport.setGroupGoal(target, cwd:session.cwd, expected:current, objective:objective, status:status)
        if current == nil, let instance = updated.instanceID { try store.set(key, instance) }
        if updated.status == .paused {
            try setManualGoalHold(session.id,String(decoding:try JSONEncoder().encode(ManualGoalHold(goal:updated,action:"pause")),as:UTF8.self))
            cancelCapacityResume(session.id)
            cancelCodexProgressCheck(session.id)
        } else if updated.status == .active { try setManualGoalHold(session.id,"") }
        log(AuditEvent(sessionID:session.id,summary:"그룹 Goal " + action,outcome:"Goal 변경 확인",source:"세션 그룹",tool:"manage_group_member_goal",request:leader.id.uuidString))
        return try details(updated)
    }

    private func manageGroupTask(_ object: JSONObject) async throws -> JSONObject {
        guard let gid = try GroupWaitRequest.uuid(object,"groupID"), let mid = try GroupWaitRequest.uuid(object,"memberID"),
              let id = try GroupWaitRequest.uuid(object,"taskID"), let action = object["action"] as? String,
              ["takeOwnership","closeWithoutReport","cancelQueued"].contains(action) else { throw RemoteHTTPError(400,"대상 작업과 처리 방법을 지정해주세요.") }
        let observed = try await sessionGroupSessions()
        let (caller,proof) = try await sessionGroupCaller(object,observed:observed)
        guard proof != "provided_conversation_id", let group = try SessionGroupStore(directory:paths.directory).load().first(where:{ $0.id == gid }),
              let leader = group.members.first(where:{ groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }),
              group.isLeader(leader.id), group.canDirect(leader.id,worker:mid), action == "cancelQueued" || pendingClear(groupID: gid, memberID: mid)?.phase != "issued" else { throw RemoteHTTPError(403,"현재 직속 구성원의 그룹장만 처리할 수 있습니다.") }
        var state = try groupOrchestration()
        if action == "cancelQueued" {
            guard let item = state.queue?.first(where:{ $0.assignment.id == id && $0.assignment.groupID == gid && $0.assignment.workerMemberID == mid }),
                  !groupWorkerActions.contains(item.assignment.workerSessionID),
                  !state.assignments.contains(where:{ $0.id == id }) else { throw RemoteHTTPError(409,"대기 중인 예약을 확인해주세요.") }
            state.queue?.removeAll { $0.assignment.id == id }
        } else {
            guard let task = state.current(groupID:gid,workerMemberID:mid), task.id == id, !groupWorkerActions.contains(task.workerSessionID) else { throw RemoteHTTPError(409,"현재 작업이 변경됐거나 전송 중입니다.") }
            if action == "closeWithoutReport", task.closedWithoutReport == true { return ["taskID":id.uuidString,"stage":action] }
            try state.resolve(id,parent:leader.id,session:caller.id,close:action == "closeWithoutReport")
        }
        try saveGroupOrchestration(state)
        if let task = state.assignments.first(where:{ $0.id == id }) {
            try groupMailbox().retireTaskNotice(id)
            try groupMailbox().taskEvent(task,kind:action)
        }
        scheduleGroupDelivery()
        return ["taskID":id.uuidString,"stage":action]
    }

    private func queuedAssignmentReceipt(_ item: SessionGroupOrchestration.Queued, repeated: Bool = false) -> JSONObject {
        var result: JSONObject = ["taskID": item.assignment.id.uuidString, "workerMemberID": item.assignment.workerMemberID.uuidString,
            "stage": "queued", "delivery": "queued", "alreadyRecorded": repeated]
        result["afterTaskID"] = item.after?.uuidString
        result["clearRequestID"] = item.waitingForClear?.uuidString
        if item.waitingForClear != nil { result["message"] = "배정을 접수했습니다. 새 세션 ID가 확인되면 자동으로 전달합니다." }
        return result
    }
    func dispatchQueuedGroupTasks() async {
        guard let state = try? groupOrchestration(), let items = state.queue, !items.isEmpty, !snapshot.paused,
              Date().timeIntervalSince(lastQueueScan) >= 10 else { return }
        lastQueueScan = Date()
        let waiting = items.filter { $0.waitingForClear != nil }
        let runtimes = Set(waiting.map { $0.assignment.workerSessionID })
        nextQueuedClearProbe = nextQueuedClearProbe.filter { runtimes.contains($0.key) }
        for item in items {
            let next = item.assignment
            do {
                var latest = try groupOrchestration()
                guard latest.queue?.contains(where:{ $0.assignment.id == next.id }) == true else { continue }
                if !latest.assignments.contains(where:{ $0.id == next.id }) {
                    guard let pending = latest.queue?.first(where: { $0.assignment.id == next.id }), latest.ready(pending) else { continue }
                    var args: JSONObject = ["tool":next.replacesTaskID == nil ? "assign_group_task" : "replace_group_task","owner":next.id.uuidString,"sessionID":next.parentSessionID,
                        "conversationID":pending.parentConversation,"groupID":next.groupID.uuidString,"memberID":next.workerMemberID.uuidString,
                        "task":next.task,"requestID":next.id.uuidString,"permissionPriority":(next.permissionPriority ?? .urgent).rawValue]
                    args["workScope"] = next.workScope
                    args["allowScopeConflict"] = pending.allowScopeConflict
                    args["taskID"] = next.replacesTaskID?.uuidString
                    _ = try await performGroupMCPAction(args, queuedID:next.id)
                    latest = try groupOrchestration()
                }
                guard latest.assignments.contains(where: { $0.id == next.id }) else { continue }
                latest.queue?.removeAll { $0.assignment.id == next.id }
                try saveGroupOrchestration(latest)
            } catch {
                if var latest = try? groupOrchestration(), let index = latest.queue?.firstIndex(where:{ $0.assignment.id == next.id }),
                   latest.queue?[index].hold != error.localizedDescription {
                    latest.queue?[index].hold = String(error.localizedDescription.prefix(180))
                    try? saveGroupOrchestration(latest)
                }
            }
        }
        // Normal clear processing handles pending receipts. Probe only a delayed receipt
        // with an unsent assignment, after other workers have had their delivery opportunity.
        for item in waiting {
            let task = item.assignment, runtime = task.workerSessionID
            guard nextQueuedClearProbe[runtime, default: .distantPast] <= Date(),
                  let current = sessions[runtime], current.phase != .ended,
                  let jobID = item.waitingForClear, let owner = (try? loadGroupClears())?.first(where: { $0.id == jobID }),
                  let binding = owner.targets.first(where: { $0.identifies(current) }),
                  let latest = latestMemberClear(groupID: owner.groupID, memberID: binding.memberID),
                  latest.target.phase == "needs_review", latest.target.identifies(current),
                  (try? groupOrchestration().queue?.contains { $0.assignment.id == task.id && $0.waitingForClear == jobID }) == true
            else { continue }
            nextQueuedClearProbe[runtime] = Date().addingTimeInterval(60)
            // Finish the original explicit clear's delayed identity check.
            // Never query a busy composer or reissue the clear itself.
            do { _ = try await refreshSessionGroupMemberID(groupID: owner.groupID, memberID: binding.memberID,
                                                           expectedRuntimeID: runtime, requireIdleIdentityProbe: true) }
            catch { /* Keep the reservation until this same terminal confirms its new conversation. */ }
            break
        }
    }

    private func retryGroupSubmission(_ object: JSONObject) async throws -> JSONObject {
        guard let group = try GroupWaitRequest.uuid(object,"groupID"), let member = try GroupWaitRequest.uuid(object,"memberID"),
              let id = try GroupWaitRequest.uuid(object,"messageID") else { throw RemoteHTTPError(400,"원래 메시지 또는 배정 ID가 필요합니다.") }
        let (saved,target,endpoint) = try await groupEvidenceTarget(object,groupID:group,memberID:member,workerControl:true)
        guard let live = endpoint, let conversation = live.conversationID, groupWorkerActions.insert(live.id).inserted else { throw GroupJobProvider.stale() }
        defer { groupWorkerActions.remove(live.id) }
        let box = try groupMailbox()
        func validate() throws {
            guard !snapshot.paused, !remoteInputStopped, !groupClearActive(group), !sendingMessages.contains(live.id),
                  let current = sessions[live.id], !current.pendingInTerminal, ![.approval,.ended,.working].contains(current.phase),
                  let currentGroup = try SessionGroupStore(directory:paths.directory).load().first(where:{ $0.id == group }),
                  currentGroup.sameMembership(as:saved), currentGroup.members.contains(target) else { throw GroupJobProvider.stale() }
            if let msg = try box.message(id) {
                guard msg.groupID == group, msg.recipientID == member, msg.acknowledgedAt == nil, msg.lastResult != "superseded" else { throw GroupJobProvider.stale() }
            } else {
                guard let task = try groupOrchestration().current(groupID:group,workerMemberID:member), task.id == id, task.status == .working,
                      task.workerConversationID == conversation, task.workerSessionID == live.id else { throw GroupJobProvider.stale() }
            }
        }
        try validate()
        guard [.terminal,.iterm,.tmux].contains(live.session.terminal), let prompt = try box.submissionPrompt(id,conversation:conversation) else { throw GroupJobProvider.stale() }
        let frame = try await remoteTerminal(sessionID:live.id,realtime:true,textOnly:true, requireFresh: true)
        guard frame.inputReason == nil, frame.outputReason == nil, Self.matchesGroupDraft(prompt,screen:frame.screen,agent:live.session.agent),
              !(await nativeUserInputHasPriority(live.id,backgroundOnly:true)) else { throw RemoteHTTPError(409,"입력창과 저장된 제출 원문이 일치하지 않습니다.") }
        if live.session.agent == .claude, ClaudeComposerReadiness.framedCandidate(frame.screen) == prompt {
            guard let channel = live.claudePromptChannel, await ClaudePromptBridge.state(path:channel,paths:paths,conversation:conversation,expectedDraft:prompt) == "matchingDraft" else { throw GroupJobProvider.stale() }
        }
        let (_,_,confirmed) = try await groupEvidenceTarget(object,groupID:group,memberID:member,workerControl:true)
        guard confirmed?.id == live.id, confirmed?.conversationID == conversation else { throw GroupJobProvider.stale() }
        try validate()
        guard try box.claimManualEnter(id,conversation:conversation,prompt:prompt) else { throw RemoteHTTPError(409,"이 제출에 이미 Enter를 요청했습니다.") }
        do {
            let input: JSONObject = ["kind":"enter","revision":frame.revision,"sessionID":live.id]
            _ = try await remoteInput(input,automaticAuthorization:{ try validate() },authorizationSource:"그룹장 제출 재시도",backgroundOnly:true)
        } catch {
            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" { try box.releaseManualEnter(id,conversation:conversation,prompt:prompt) }
            throw error
        }
        return ["messageID":id.uuidString,"stage":"enterSent"]
    }

    private func groupObservation(_ tool: String, _ object: JSONObject) async throws -> JSONObject {
        guard let groupID = try GroupWaitRequest.uuid(object, "groupID") else { throw RemoteHTTPError(400, "그룹 ID가 필요합니다.") }
        func leader() async throws -> SessionGroup {
            let (group, caller) = try await groupMailboxCaller(object, groupID: groupID, verified: true)
            guard group.isLeader(caller.id) else { throw RemoteHTTPError(403, "그룹장만 조회할 수 있습니다.") }
            return group
        }
        let group = try await leader()
        let box = try groupMailbox()
        if tool == "watch_group_events" {
            func number(_ key: String, max: Int) throws -> Int {
                guard let raw = object[key] else { return 0 }
                guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let value = Int(n.stringValue),
                      (0...max).contains(value) else { throw RemoteHTTPError(400, "조회 범위를 확인해주세요.") }
                return value
            }
            let cursor = try number("cursor", max: Int.max)
            let deadline = Date().addingTimeInterval(Double(try number("waitSeconds", max: 20)))
            let observation = box.observeEvents()
            var rows = try box.events(group: groupID, after: cursor)
            while rows.isEmpty && Date() < deadline {
                await observation.waitForChange(timeout: min(2, max(0, deadline.timeIntervalSinceNow)))
                try Task.checkCancellation()
                rows = try box.events(group: groupID, after: cursor)
            }
            guard try await leader().sameMembership(as: group) else { throw RemoteHTTPError(409, "그룹이 변경됐습니다.") }
            let names = Dictionary(uniqueKeysWithValues: group.members.map { ($0.id.uuidString,$0.nickname ?? $0.title) })
            let page = rows.prefix(50).map { row in
                var result = row
                if let id = row["memberID"] as? String { result["memberName"] = names[id] }
                return result
            }
            return ["events":page, "cursor":page.last?["cursor"] ?? cursor, "hasMore":rows.count > 50]
        }
        guard let id = try GroupWaitRequest.uuid(object, "messageID"), let message = try box.message(id),
              message.groupID == groupID else { throw RemoteHTTPError(404, "해당 그룹의 메시지를 찾을 수 없습니다.") }
        var draftAt: Date?
        if message.acknowledgedAt == nil, ["direct_attempting","direct_submitted","direct_unknown"].contains(message.lastResult),
           let (_, _, live) = try? await groupEvidenceTarget(object, groupID: groupID, memberID: message.recipientID),
           let conversation = live?.conversationID, let live,
           let prompt = try box.submissionPrompt(id, conversation: conversation),
           let frame = try? await remoteTerminal(sessionID: live.id, realtime: true, textOnly: true, requireFresh: true),
           frame.outputReason == nil, Self.matchesGroupDraft(prompt, screen: frame.screen, agent: live.session.agent),
           let (_, _, confirmed) = try? await groupEvidenceTarget(object, groupID: groupID, memberID: message.recipientID),
           confirmed?.id == live.id, confirmed?.conversationID == conversation { draftAt = frame.observedAt }
        guard try await leader().sameMembership(as: group), let latest = try box.message(id) else { throw RemoteHTTPError(409, "조회 중 그룹이 변경됐습니다.") }
        var result = try box.deliveryExplanation(latest)
        if let draftAt, latest.acknowledgedAt == nil, latest.lastResult == message.lastResult {
            result["stage"] = "draftVisible"; result["evidence"] = "exactComposerMatch"
            result["nextAction"] = "inspectComposer"; result["observedAt"] = InternetTimestamp.shared.string(from: draftAt)
        }
        return result
    }

    private static func matchesGroupDraft(_ text: String, screen: String, agent: AgentKind) -> Bool {
        guard !RemoteMessageReadiness.hasMenu(screen, agent: agent), ActivityDetector.detect(screen, agent: agent).phase != .working else { return false }
        if agent == .claude { return ClaudeComposerReadiness.containsOnly(text, screen: screen) }
        let marker = agent == .agy ? ">" : "›"
        var lines = PromptDetector.normalizedLines(screen)
        guard let i = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(marker) }),
              lines[i].trimmingCharacters(in: .whitespaces) == marker + " " + text else { return false }
        lines[i] = marker
        return emptyGroupComposer(lines.joined(separator: "\n"), agent: agent)
    }

    private func clearGroupComposer(_ object: JSONObject) async throws -> JSONObject {
        guard let group = try GroupWaitRequest.uuid(object, "groupID"), let member = try GroupWaitRequest.uuid(object, "memberID") else { throw RemoteHTTPError(400, "그룹과 대상 구성원을 지정해주세요.") }
        let (saved, target, live) = try await groupEvidenceTarget(object, groupID: group, memberID: member, workerControl: true)
        guard let live, let conversation = live.conversationID, groupWorkerActions.insert(live.id).inserted else { throw RemoteHTTPError(409, "작업자 연결을 확인해주세요.") }
        defer { groupWorkerActions.remove(live.id) }
        func validate() throws {
            guard !snapshot.paused, !groupClearActive(group), !sendingMessages.contains(live.id),
                  let current = sessions[live.id], !current.pendingInTerminal, ![.working,.approval,.ended].contains(current.phase),
                  let latest = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == group }),
                  latest.sameMembership(as: saved), latest.members.contains(target) else { throw RemoteHTTPError(409, "대상 또는 입력 상태가 변경됐습니다.") }
        }
        try validate()
        let frame = try await remoteTerminal(sessionID: live.id, realtime: true, textOnly: true, requireFresh: true)
        let agent = live.session.agent
        guard frame.inputReason == nil, frame.outputReason == nil, !RemoteMessageReadiness.hasMenu(frame.screen, agent: agent),
              ActivityDetector.detect(frame.screen, agent: agent).phase != .working else { throw RemoteHTTPError(409, "대기 중인 입력창을 확인해주세요.") }
        let marker = agent == .codex ? "›" : agent == .agy ? ">" : "❯"
        let line = PromptDetector.normalizedLines(frame.screen).map { $0.trimmingCharacters(in: .whitespaces) }.last { $0.hasPrefix(marker + " ") }
        let draft = line.map { String($0.dropFirst(2)) } ?? ""
        let matches = !draft.isEmpty && Self.matchesGroupDraft(draft, screen: frame.screen, agent: agent)
        if Self.emptyGroupComposer(frame.screen, agent: agent) { return ["stage":"empty"] }
        guard matches else { throw RemoteHTTPError(409, "입력 중인 초안을 식별하지 못했습니다.") }
        if agent == .claude, let candidate = ClaudeComposerReadiness.framedCandidate(frame.screen), candidate == draft {
            guard let channel = live.claudePromptChannel,
                  await ClaudePromptBridge.state(path: channel, paths: paths, conversation: conversation, expectedDraft: draft) == "matchingDraft" else { throw RemoteHTTPError(409, "Claude 자동추천과 구분되는 초안을 확인해주세요.") }
        }
        guard let token = object["draftToken"] as? String else { return ["stage":"draft","draftToken":frame.revision,"characters":draft.count] }
        let (_, _, confirmed) = try await groupEvidenceTarget(object, groupID: group, memberID: member, workerControl: true)
        guard token == frame.revision, confirmed?.id == live.id, confirmed?.conversationID == conversation,
              [.terminal,.iterm,.tmux].contains(live.session.terminal),
              !(await nativeUserInputHasPriority(live.id, backgroundOnly:true)) else { throw RemoteHTTPError(409, "초안 또는 대상이 변경됐거나 입력이 진행 중입니다.") }
        _ = try await remoteInput(["kind":"eraseLine","revision":token,"sessionID":live.id], automaticAuthorization: { try validate() }, authorizationSource:"그룹장 입력창 비우기", backgroundOnly:true)
        let after = try await remoteTerminal(sessionID: live.id, realtime:true, textOnly:true, requireFresh: true)
        return ["stage":Self.groupComposerIdle(after, agent: agent) ? "cleared" : "unconfirmed"]
    }

    private func interruptGroupTask(_ object: JSONObject, localGroup: SessionGroup? = nil) async throws -> JSONObject {
        guard let group = try GroupWaitRequest.uuid(object, "groupID"), let member = try GroupWaitRequest.uuid(object, "memberID"),
              let taskID = try GroupWaitRequest.uuid(object, "taskID") else { throw RemoteHTTPError(400, "그룹·구성원·현재 작업 ID를 지정해주세요.") }
        let (saved, target, endpoint) = try await groupEvidenceTarget(object, groupID: group, memberID: member, workerControl: true, localGroup: localGroup)
        guard let endpoint, let session = sessions[endpoint.id],
              groupWorkerActions.insert(endpoint.id).inserted else { throw RemoteHTTPError(409, "작업자 연결 또는 진행 중인 요청을 확인해주세요.") }
        defer { groupWorkerActions.remove(endpoint.id) }
        let explicitClaude = object["tool"] as? String == "interrupt_group_task" && session.agent == .claude
        func validate() throws {
            guard !snapshot.paused, !remoteInputStopped, !groupClearActive(group),
                  let current = sessions[endpoint.id], current.phase != .ended, !current.pendingInTerminal,
                  let assignment = try groupOrchestration().current(groupID: group, workerMemberID: member),
                  assignment.id == taskID, (assignment.status == .working || explicitClaude && [.completed,.reported].contains(assignment.status)), assignment.isDelivered,
                  assignment.workerSessionID == endpoint.id, assignment.workerConversationID == endpoint.conversationID,
                  let latest = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == group }),
                  latest.sameMembership(as: saved), latest.members.contains(target) else { throw RemoteHTTPError(409, "그룹 또는 작업자의 현재 배정이 바뀌었습니다.") }
        }
        try validate()
        guard let assignment = try groupOrchestration().current(groupID:group,workerMemberID:member) else { throw GroupJobProvider.stale() }
        if let receipt = assignment.codexQueueReceipt, let thread = assignment.workerConversationID {
            let destination = try await questionTransport.prepareQueue(session, thread)
            guard destination.queueAvailable, destination.threadID == thread, destination.home == endpoint.providerHome else { throw GroupJobProvider.stale() }
            try await codexQueue.validate(destination, session.cwd)
            let pending = try await codexQueue.list(destination)
            try validate()
            try validateCodexQueueSession(session, threadID: thread)
            if pending.contains(where: { $0.id == receipt }) {
                let deleted = try await codexQueue.delete(destination, [receipt])
                guard deleted.removed == [receipt] else { throw RemoteHTTPError(409, "대기 작업이 실행 중인지 다시 확인해주세요.") }
                var latest = try groupOrchestration()
                latest.checkpointInterrupt(taskID, text: "실행 전 Codex 대기열에서 취소했습니다.")
                try saveGroupOrchestration(latest)
                return ["taskID":taskID.uuidString, "stage":"stopped", "escapeSent":false]
            }
        }
        let stopPrompt = "배정 " + taskID.uuidString + "에서 시작해 대기 중인 백그라운드 Bash 셸을 확인하세요. 이 대화의 해당 배정에 속한 셸 하나가 확인될 때만 그 작업 ID로 TaskStop을 호출하고 결과를 알려주세요. 대상이 불분명하면 중단하지 말고 이유를 알려주세요."
        if let prior = assignment.backgroundInterrupt, object["tool"] as? String == "interrupt_group_task" {
            var reply: JSONObject = ["taskID":taskID.uuidString,"alreadyRequested":true,"escapeSent":false,"checkpoint":assignment.backgroundCheckpoint ?? ""]
            if prior == "claudeTaskStop" {
                let reader = groupTranscriptReader
                let result = await Task.detached { reader.completion(endpoint,after:assignment.sentAt,task:stopPrompt) }.value
                try validate()
                reply["stage"] = result == nil ? "workerStopRequested" : "workerReplied"
                reply["workerReply"] = result.map { String($0.summary.prefix(300)) }
            }
            else if prior.hasPrefix("fetch:") { reply["stage"] = ClaudeFetchInterrupt.status(prior) }
            else if let conversation = endpoint.conversationID {
                reply["jobID"] = prior
                reply["stage"] = try groupMailbox().backgroundJobs(group:group,member:member,session:endpoint.id,conversation:conversation,id:prior).first?.status ?? "unknown"
            }
            return reply
        }
        let frame = try await remoteTerminal(sessionID: endpoint.id, realtime: true, textOnly: true, requireFresh: true)
        guard !sendingMessages.contains(endpoint.id), !(await nativeUserInputHasPriority(endpoint.id, backgroundOnly: true)) else {
            throw RemoteHTTPError(409, "원래 터미널에서 입력이 진행 중입니다.")
        }
        let (_, _, confirmed) = try await groupEvidenceTarget(object, groupID: group, memberID: member, workerControl: true, localGroup: localGroup)
        try validate()
        let agyWorking = session.agent == .agy && sessions[session.id]?.phase == .working &&
            ActivityDetector.nonemptyTail(frame.screen).suffix(6).joined(separator: " ").range(of: #"(?i)esc(?:ape)? to (?:cancel|interrupt|stop)"#, options: .regularExpression) != nil
        guard confirmed?.id == endpoint.id, confirmed?.conversationID == endpoint.conversationID, frame.outputReason == nil,
              frame.inputReason == nil, !RemoteMessageReadiness.hasMenu(frame.screen, agent: session.agent) else { throw GroupJobProvider.stale() }
        if assignment.codexQueueReceipt != nil, Self.groupComposerIdle(frame, agent: .codex) {
            return ["taskID":taskID.uuidString, "stage":"stopped", "escapeSent":false]
        }
        if object["tool"] as? String == "interrupt_group_task", session.agent == .claude, Self.groupComposerIdle(frame,agent:.claude),
           let count = ActivityDetector.backgroundCount(frame.screen,agent:.claude), count > 0 {
            let jobs = try? await refreshBackgroundJobs(endpoint,group:saved,member:target)
            let ids = jobSnapshots[jobKey(group,member,endpoint)]?.ids ?? []
            let active = (jobs ?? []).filter { ids.contains($0.id) }
            try validate()
            let checkpoint = String(frame.screen.suffix(1600))
            let candidates = active.filter { $0.taskID == taskID || ($0.taskID == nil && count == 1 && $0.startedAt.map { $0 >= assignment.sentAt } == true) }
            let selected = candidates.count == 1 ? candidates.first : nil
            if selected == nil && count != 1 {
                return ["stage":"selectBackgroundJob","taskID":taskID.uuidString,"backgroundRunning":count,"jobs":active.map(\.json),"nextTool":"list_group_background_jobs","escapeSent":false]
            }
            guard selected != nil || active.isEmpty || active.allSatisfy({ $0.taskID == nil && $0.startedAt == nil }) else {
                return ["stage":"checkBackgroundOwnership","jobs":active.map(\.json),"taskID":taskID.uuidString,"escapeSent":false]
            }
            let fetch: ClaudeFetchInterrupt.Target?
            if selected == nil, active.isEmpty, count == 1, frame.screen.range(of:#"\bgit\s+fetch\b"#,options:.regularExpression) != nil {
                fetch = try? await Task.detached { try ClaudeFetchInterrupt.find(session,after:assignment.sentAt) }.value
            } else { fetch = nil }
            func reserve(_ target: String) throws {
                try validate()
                var state = try groupOrchestration()
                state.recordBackgroundInterrupt(taskID,target:target,screen:checkpoint)
                try saveGroupOrchestration(state)
            }
            do {
                if let selected {
                    var params = object
                    params["jobID"] = selected.id
                    let result = try await groupBackgroundAction(params,stop:true,localGroup:localGroup) { try reserve(selected.id) }
                    guard let status = result["status"] as? String, status != "running" else {
                        throw RemoteHTTPError(409,"셸 종료 요청이 접수되지 않았습니다.",diagnostics:["delivery":"not_started"])
                    }
                    return ["taskID":taskID.uuidString,"jobID":selected.id,"stage":status,"escapeSent":false,"checkpoint":checkpoint]
                }
                if let fetch {
                    let (_,_,bound) = try await groupEvidenceTarget(object,groupID:group,memberID:member,workerControl:true,localGroup:localGroup)
                    let liveFrame = try await remoteTerminal(sessionID:endpoint.id,realtime:true,textOnly:true, requireFresh: true)
                    guard bound?.id == endpoint.id, bound?.conversationID == endpoint.conversationID,
                          liveFrame.screen == frame.screen, Self.groupComposerIdle(liveFrame,agent:.claude),
                          !(await nativeUserInputHasPriority(endpoint.id,backgroundOnly:true)) else { throw GroupJobProvider.stale() }
                    try reserve(fetch.token)
                    try ClaudeFetchInterrupt.stop(fetch,session:session,after:assignment.sentAt)
                    return ["taskID":taskID.uuidString,"stage":ClaudeFetchInterrupt.status(fetch.token),"escapeSent":false,"checkpoint":checkpoint]
                }
                try await sendGroupLine(session,text:stopPrompt,groupTarget:endpoint) {
                    let (_,_,latest) = try await self.groupEvidenceTarget(object,groupID:group,memberID:member,workerControl:true,localGroup:localGroup)
                    let fresh = try await self.remoteTerminal(sessionID:endpoint.id,realtime:true,textOnly:true, requireFresh: true)
                    guard latest?.id == endpoint.id, latest?.conversationID == endpoint.conversationID,
                          Self.groupComposerIdle(fresh,agent:.claude), ActivityDetector.backgroundCount(fresh.screen,agent:.claude) == 1,
                          !(await self.nativeUserInputHasPriority(endpoint.id,backgroundOnly:true)) else { throw GroupJobProvider.stale() }
                    try reserve("claudeTaskStop")
                    return fresh.screen
                }
                return ["taskID":taskID.uuidString,"stage":"workerStopRequested","escapeSent":false,"checkpoint":checkpoint]
            } catch {
                if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" {
                    var state = try groupOrchestration()
                    state.recordBackgroundInterrupt(taskID,target:nil,screen:nil)
                    try saveGroupOrchestration(state)
                }
                throw error
            }
        }
        if let previous = assignment.interruptCheckpoint {
            return ["taskID": taskID.uuidString, "alreadyRequested": true, "checkpoint": previous]
        }
        guard assignment.status == .working, agyWorking || ActivityDetector.detect(frame.screen, agent: session.agent).phase == .working else {
            throw RemoteHTTPError(409, "실행 중인 작업 화면을 확인하지 못했습니다.")
        }
        var state = try groupOrchestration()
        let checkpoint = String(frame.screen.suffix(1600))
        state.checkpointInterrupt(taskID, text: checkpoint); try saveGroupOrchestration(state)
        do {
            var input: JSONObject = ["sessionID": endpoint.id, "revision": frame.revision, "kind": "escape"]
            if usesOrcaSnapshot(session), let stream = frame.streamID { input["relay"] = true; input["streamID"] = stream }
            _ = try await remoteInput(input,
                automaticAuthorization: { try validate() }, authorizationSource: "그룹장 작업 중단", backgroundOnly: true)
        } catch {
            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" {
                var latest = try groupOrchestration(); latest.checkpointInterrupt(taskID, text: nil); try saveGroupOrchestration(latest)
            }
            throw error
        }
        return ["taskID": taskID.uuidString, "escapeSent": true, "checkpoint": checkpoint]
    }

    private func groupTerminalEvidence(_ object: JSONObject) async throws -> JSONObject {
        guard let groupID = try GroupWaitRequest.uuid(object, "groupID"), let memberID = try GroupWaitRequest.uuid(object, "memberID") else {
            throw RemoteHTTPError(400, "그룹 ID와 구성원 ID를 지정해주세요.")
        }
        let (_, member, before) = try await groupEvidenceTarget(object, groupID: groupID, memberID: memberID)
        guard let before, UUID(uuidString: member.conversationID) != nil, remoteCanRead(before.session) else {
            throw RemoteHTTPError(409, "구성원의 대화 ID와 원본 터미널 화면 연결을 확인해주세요.")
        }
        func confirmedTarget() async throws -> (SessionGroupMember, SessionGroupLiveSession) {
            try Task.checkCancellation()
            let (_, latest, after) = try await groupEvidenceTarget(object, groupID: groupID, memberID: memberID)
            guard let after, after.id == before.id, after.session.pid == before.session.pid,
                  after.session.started == before.session.started, after.session.tty == before.session.tty,
                  after.session.terminal == before.session.terminal, after.session.screenHandle == before.session.screenHandle,
                  after.conversationID == before.conversationID, latest.conversationID == member.conversationID,
                  after.providerHome == before.providerHome, remoteCanRead(after.session), !remoteInputStopped else {
                throw RemoteHTTPError(409, "조회 중 구성원의 연결이 바뀌었습니다. 다시 조회해주세요.")
            }
            return (latest, after)
        }
        let frame: RemoteTerminalFrame
        var retried = false
        while true {
            do {
                frame = try await remoteTerminal(sessionID: before.id, realtime: true, textOnly: true, reuseCompletedText: false)
                break
            } catch {
                try Task.checkCancellation()
                guard let host = ScreenHost(kind: before.session.terminal), [.terminal, .iterm].contains(host),
                      (error as? AutomationIPC.Failure) == .busy || error is AutomationIPC.ReadNotStarted || TerminalAppleEvents.isTransientReadFailure(error) else { throw error }
                let delay = AutomationIPC.shared.readRetryDelay(host.title)
                guard !retried else {
                    throw RemoteHTTPError(503, "\(host.title) 응답이 지연되어 구성원의 현재 화면을 읽지 못했습니다. 잠시 후 get_group_member_terminal로 다시 조회해주세요.",
                                          diagnostics: ["retryable": "true", "retryAfterSeconds": String(Int(ceil(delay)))])
                }
                retried = true
                try await Task.sleep(for: .seconds(delay))
                _ = try await confirmedTarget()
            }
        }
        if let reason = frame.outputReason { throw RemoteHTTPError(409, reason) }
        let (latest, after) = try await confirmedTarget()
        let tail = frame.screen.utf8.suffix(12000).drop(while: { $0 & 0xc0 == 0x80 })
        return ["groupID": groupID.uuidString, "memberID": memberID.uuidString, "conversationID": latest.conversationID,
                "title": latest.nickname ?? latest.title, "phase": groupDisplayPhase(after.session, observation: after).rawValue,
                "observedAt": InternetTimestamp.shared.string(from: frame.observedAt), "screen": String(decoding: tail, as: UTF8.self),
                "truncated": tail.count < frame.screen.utf8.count]
    }

    private func groupMailboxSummary(groupID: UUID, memberID: UUID, summary: Bool) -> JSONObject {
        do {
            let limit = summary ? 3 : 20
            let inbox = try groupMailbox().list(groupID: groupID, memberID: memberID, limit: limit + 1)
            let outbox = try groupMailbox().list(groupID: groupID, memberID: memberID, outbox: true, limit: limit + 1)
            return ["inbox": inbox.prefix(limit).map { summary ? $0.preview(outbox: false) : $0.json }, "outbox": outbox.prefix(limit).map { summary ? $0.preview(outbox: true) : $0.json },
                    "inboxHasMore": inbox.count > limit, "outboxHasMore": outbox.count > limit,
                    "message": summary ? "미리보기는 수신 확인 대상에서 제외하세요. get_group_messages로 원문을 읽으세요." : "조회는 수신 확인이 아닙니다. 받은 messageID를 ack_group_messages로 확인하세요. get_group_messages에서 다음 페이지와 수신 완료 상태를 조회할 수 있습니다."]
        } catch { return ["error": error.localizedDescription] }
    }

    public func mcpAction(_ object: JSONObject) async throws -> JSONObject {
        try await performGroupMCPAction(object, queuedID:nil)
    }

    private func performGroupMCPAction(_ request: JSONObject, queuedID: UUID?, batchSessions: [SessionGroupLiveSession]? = nil) async throws -> JSONObject {
        let object = try await CodexGroupDelegation.request(request)
        guard let owner = object["owner"] as? String, UUID(uuidString: owner) != nil,
              let tool = object["tool"] as? String else { throw RemoteHTTPError(400, "MCP 연결 정보가 필요합니다.") }
        if tool == "connection_initialized" {
            guard snapshot.sessionRestart?.items.contains(where: { $0.isMCPRecovery && !$0.phase.isFinished }) == true,
                  let number = object["parentPID"] as? Int, let pid = Int32(exactly: number), pid > 1 else { return [:] }
            let seen = Date()
            let reader = singleProcessReader
            if let agent = try? await Task.detached(operation: { try ProcessDiscovery.enclosingAgent(of: pid, reader: reader) }).value {
                mcpInitializations = mcpInitializations.filter { seen.timeIntervalSince($0.value.at) < 120 }
                mcpInitializations[agent.key] = (owner, seen)
            }
            return [:]
        }
        observeGroupMCPIdentity(object, owner: owner)
        func encoded<T: Encodable>(_ value: T) throws -> Any {
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            return try JSONSerialization.jsonObject(with: encoder.encode(value))
        }
        func urls(_ fragment: String) -> [String] { webStatus.directURLs.map { $0 + "/#" + fragment } }
        switch tool {
        case "get_group_topology", "set_group_relationship", "manage_group_subgroup":
            let observed = try await sessionGroupSessions()
            let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
            let store = SessionGroupStore(directory: paths.directory), groups = try store.load()
            guard attribution != "provided_conversation_id", let sourceID = try GroupWaitRequest.uuid(object, "groupID"),
                  let source = groups.first(where: { $0.id == sourceID }),
                  let actor = source.members.first(where: { groupMemberIsCaller($0, in: source, caller: caller, observed: observed) }),
                  source.isLeader(actor.id) else { throw RemoteHTTPError(403, "현재 세션이 그룹장인 그룹을 지정해주세요.") }
            if tool == "manage_group_subgroup" {
                guard !groupClearActive(sourceID) else { throw RemoteHTTPError(409, "그룹 초기화 중입니다.") }
                return try manageSubgroup(object, source: source, actor: actor.id, groups: groups, observed: observed)
            }
            let managed = source.managedSubgroups(for: actor.id, in: groups)
            let whole = source.hasGroupAuthority(actor.id)
            let scope = whole ? SessionGroup.downstream(of: sourceID, in: groups) : (tool == "get_group_topology" ? managed.union([sourceID]) : [sourceID])
            let target = try GroupWaitRequest.uuid(object, "targetGroupID")
            if let target, !scope.contains(target) { throw RemoteHTTPError(403, "관리 가능한 산하 그룹을 선택해주세요.") }
            func inBranch(_ member: UUID, group: SessionGroup) -> Bool {
                if group.id != sourceID { return scope.contains(group.id) }
                if source.reaches(actor.id, member: member) { return true }
                return whole && !source.isLeader(member) && source.parentIDs(of: member).isEmpty
            }
            if tool == "get_group_topology" {
                let result: [JSONObject] = groups.filter { scope.contains($0.id) && (target == nil || $0.id == target) }.map { group in
                    let members: [JSONObject] = group.members.map { member in
                        ["id":member.id.uuidString, "name":member.nickname ?? member.title, "isLeader":group.isLeader(member.id),
                         "parentMemberIDs":group.parentIDs(of:member.id).map(\.uuidString),
                         "canEdit":(whole || group.id == sourceID) && inBranch(member.id, group: group) && (member.id != actor.id || whole || group.id != sourceID)]
                    }
                    return ["id":group.id.uuidString, "name":group.name, "canManageSubgroup":managed.contains(group.id),
                            "subgroupParentID":group.subgroupParentID?.uuidString as Any? ?? NSNull(), "parentGroupIDs":group.parentGroupIDs.map(\.uuidString), "members":members]
                }
                return ["groups":result, "canEditGroupLinks":whole]
            }
            guard let target, let index = groups.firstIndex(where: { $0.id == target }),
                  let action = object["action"] as? String, ["connect","disconnect"].contains(action) else {
                throw RemoteHTTPError(400, "targetGroupID와 connect 또는 disconnect를 지정해주세요.")
            }
            guard !groupClearActive(target), !groupClearActive(sourceID) else { throw RemoteHTTPError(409, "그룹 초기화가 끝난 뒤 관계를 변경해주세요.") }
            let member = try GroupWaitRequest.uuid(object, "memberID"), parent = try GroupWaitRequest.uuid(object, "parentMemberID")
            let parentGroup = try GroupWaitRequest.uuid(object, "parentGroupID"), connect = action == "connect"
            var next = groups
            if let member, let parent, parentGroup == nil {
                guard inBranch(member, group: groups[index]), inBranch(parent, group: groups[index]),
                      target != sourceID || member != actor.id || whole else {
                    throw RemoteHTTPError(403, "그룹장 산하에 있는 구성원끼리 연결할 수 있습니다.")
                }
                next[index] = try groups[index].linkingParent(parent, to:member, connected:connect)
            } else if let parentGroup, member == nil, parent == nil {
                guard whole else { throw RemoteHTTPError(403, "그룹 간 연결을 변경할 권한이 없습니다.") }
                guard groups.contains(where: { $0.id == parentGroup }) else { throw RemoteHTTPError(404, "상위 그룹을 찾을 수 없습니다.") }
                if !connect, groups[index].subgroupParentID == parentGroup {
                    throw RemoteHTTPError(409, "결성한 상위 그룹과의 관계는 manage_group_subgroup의 dissolve로 해제해주세요.")
                }
                next[index] = try groups[index].linkingGroupParent(parentGroup, connected:connect)
            } else { throw RemoteHTTPError(400, "구성원 연결 또는 그룹 연결 중 하나를 지정해주세요.") }
            if next != groups { try store.save(next, expected:groups); refreshSessionGroupBadges() }
            return ["changed":next != groups, "targetGroupID":target.uuidString, "connected":connect]
        case "set_group_member_title", "set_group_member_tab_color":
            guard let groupID = (object["groupID"] as? String).flatMap(UUID.init(uuidString:)),
                  let memberID = (object["memberID"] as? String).flatMap(UUID.init(uuidString:)) else { throw RemoteHTTPError(400, "groupID와 memberID(UUID)를 지정해주세요.") }
            let observed = try await sessionGroupSessions()
            let (caller, _) = try await sessionGroupCaller(object, observed: observed)
            guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
                  let callerMember = group.members.first(where: { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }) else { throw RemoteHTTPError(403, "현재 세션이 속한 그룹만 변경할 수 있습니다.") }
            guard group.leaderMemberID == nil || group.canManage(callerMember.id, member: memberID) || (tool == "set_group_member_title" && callerMember.id == memberID) else { throw RemoteHTTPError(403, "다른 구성원의 이름이나 탭 색상 변경은 그룹장만 요청할 수 있습니다.") }
            guard !groupClearActive(groupID) else { throw RemoteHTTPError(409, "그룹 초기화가 끝난 뒤 탭 표시를 변경해주세요.") }
            guard let member = group.members.first(where: { $0.id == memberID }) else { throw RemoteHTTPError(404, "이 그룹에서 지정한 구성원을 찾지 못했습니다.") }
            let live = SessionGroupMatching.match(member, in: observed)
            let targetSession = live.flatMap { sessions[$0.id] }
            var customization = targetSession?.customization ?? .init()
            let title: String
            var role: String?
            if tool == "set_group_member_title" {
                guard let value = object["title"] as? String else { throw RemoteHTTPError(400, "새 탭 이름 title을 지정해주세요.") }
                title = value
                if let value = object["role"] as? String {
                    let line = SessionGroupOrchestration.oneLine(value).trimmingCharacters(in: .whitespaces)
                    guard (1...120).contains(line.count) else { throw RemoteHTTPError(400, "role은 한 줄로 1~120자로 적어주세요.") }
                    role = line
                }
            } else {
                guard let color = object["color"] as? String, color == "default" || SessionColor(rawValue: color) != nil else { throw RemoteHTTPError(400, "탭 색상을 지정해주세요. red·orange·yellow·green·blue·purple·gray·default를 지원합니다.") }
                title = customization.title.isEmpty ? TerminalTabLabel.baseTitle(targetSession?.terminalTitle ?? member.title) : customization.title
                customization.color = color == "default" ? nil : SessionColor(rawValue: color)
            }
            let label = try TerminalTabLabel(title: title, color: customization.color?.rawValue).validated()
            if tool == "set_group_member_title" {
                try setGroupMemberIdentity(groupID: groupID, memberID: memberID, nickname: label.title, role: role)
            }
            guard let session = targetSession, let live, session.phase != .ended,
                  let host = ScreenHost(kind: session.terminal), let write = screenAdapters[host]?.setTabLabel else {
                if tool == "set_group_member_title" {
                    return ["groupID": groupID.uuidString, "memberID": memberID.uuidString, "title": label.title,
                            "role": role as Any? ?? NSNull(), "groupApplied": true, "nativeApplied": false,
                            "message": "그룹 노드에 저장했습니다. 연결된 탭 표시를 변경할 수 없습니다."]
                }
                throw RemoteHTTPError(409, "탭 색상을 적용할 연결된 터미널을 확인해주세요.")
            }
            customization.title = label.title
            try setCustomization(session.id, value: customization)
            let token = UUID()
            pendingTabLabels[session.id] = (token, { [weak self] in
                guard let self, let current = self.sessions[session.id], current.pid == session.pid, current.started == session.started,
                      current.tty == session.tty, current.terminal == session.terminal, current.phase != .ended,
                      current.customization?.title == label.title, current.customization?.color?.rawValue == label.color else {
                    throw AppError.message("원래 터미널 세션이 바뀌었습니다.")
                }
                let currentGroup = try SessionGroupStore(directory: self.paths.directory).load().first { $0.id == groupID }
                guard let currentGroup, currentGroup.members.contains(where: { $0.id == callerMember.id }),
                      let currentMember = currentGroup.members.first(where: { $0.id == memberID }),
                      currentMember.runtimeID == member.runtimeID, currentMember.conversationID == member.conversationID,
                      currentGroup.leaderMemberID == nil || currentGroup.canManage(callerMember.id, member: memberID)
                        || (tool == "set_group_member_title" && callerMember.id == memberID) else {
                    throw AppError.message("그룹 구성이나 탭 표시 변경 권한이 바뀌었습니다.")
                }
                return try await self.writeTabLabel(label, session: current, write: write)
            })
            guard let actual = try await applyPendingTabLabel(session.id, token: token) else {
                return ["groupID": groupID.uuidString, "memberID": memberID.uuidString, "title": label.title,
                        "role": role as Any? ?? NSNull(), "tabTitle": NSNull(), "applied": false, "groupApplied": tool == "set_group_member_title",
                        "nativeApplied": false, "nativePending": true, "verified": false]
            }
            return ["groupID": groupID.uuidString, "memberID": memberID.uuidString, "conversationID": live.conversationID as Any? ?? NSNull(),
                    "applied": true, "verified": true, "title": label.title, "role": role as Any? ?? NSNull(), "tabTitle": actual,
                    "color": label.color as Any? ?? NSNull(), "colorMode": "title_marker", "transport": "local_terminal", "networkRequired": false]
        case "clear_session_group", "clear_group_member", "get_group_clear_status":
            guard let groupID = (object["groupID"] as? String).flatMap(UUID.init(uuidString:)) else { throw RemoteHTTPError(400, "groupID를 지정해주세요.") }
            let suppliedRequest = (object["requestID"] as? String).flatMap(UUID.init(uuidString:))
            guard (object["requestID"] == nil || suppliedRequest != nil), tool == "get_group_clear_status" || suppliedRequest != nil else { throw RemoteHTTPError(400, "새 초기화에는 재시도에도 유지할 requestID(UUID)를 지정해주세요.") }
            let selectedMemberID: UUID?
            if tool == "clear_group_member" {
                guard let id = (object["memberID"] as? String).flatMap(UUID.init(uuidString:)) else { throw RemoteHTTPError(400, "초기화할 memberID(UUID)를 지정해주세요.") }
                selectedMemberID = id
            } else { selectedMemberID = nil }
            let waitSeconds: Int
            if let raw = object["waitSeconds"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let seconds = Int(number.stringValue), (0...20).contains(seconds) else {
                    throw RemoteHTTPError(400, "waitSeconds는 0~20 사이의 정수로 지정해주세요.")
                }
                waitSeconds = seconds
            } else { waitSeconds = tool == "clear_group_member" ? 6 : 0 }
            let observed = try await sessionGroupSessions()
            let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
            guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }) else {
                throw RemoteHTTPError(403, "현재 세션이 속한 그룹만 조회하거나 초기화할 수 있습니다.")
            }
            var jobs = try loadGroupClears()
            let member = group.members.first { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }
            if tool == "get_group_clear_status" {
                let scoped = jobs.filter { $0.groupID == groupID }
                let found = suppliedRequest.flatMap { request in scoped.first { $0.includes(request: request) } }
                let previous: SessionGroupClearOperation?
                if suppliedRequest != nil { previous = found }
                else if member != nil { previous = scoped.last(where: { !$0.done }) ?? scoped.last }
                else {
                    previous = scoped.last { transitioningClearMember($0, group: group, caller: caller, attribution: attribution,
                                                                      object: object, observed: observed) != nil }
                }
                guard let reader = member ?? transitioningClearMember(previous, group: group, caller: caller, attribution: attribution, object: object, observed: observed) else {
                    throw RemoteHTTPError(403, "현재 세션이 속한 그룹만 조회할 수 있습니다.")
                }
                guard let previous else { throw RemoteHTTPError(404, "초기화 요청을 찾지 못했습니다.") }
                return try await groupClearReceipt(previous, request: suppliedRequest ?? previous.id, seconds: waitSeconds, caller: reader)
            }
            guard let callerMember = member else { throw RemoteHTTPError(403, "현재 세션이 속한 그룹만 초기화할 수 있습니다.") }
            func receipt(_ job: SessionGroupClearOperation, for request: UUID) async throws -> JSONObject {
                let selected = job.memberRequests?[request] ?? job.selectedMemberID
                // Waiting for our own CLI would keep the composer busy and postpone its clear.
                let seconds = selected == nil || selected == callerMember.id ? 0 : waitSeconds
                var result = try await groupClearReceipt(job, request: request, seconds: seconds, caller: callerMember)
                result["accepted"] = true
                if result["done"] as? Bool == false {
                    result["message"] = "초기화를 접수했습니다. 같은 requestID와 waitSeconds로 get_group_clear_status에서 새 대화 ID를 확인하세요."
                }
                return result
            }
            let request = suppliedRequest!
            if let previous = jobs.first(where: { $0.includes(request: request) }) {
                guard previous.groupID == groupID else { throw RemoteHTTPError(409, "다른 그룹에서 사용한 requestID입니다.") }
                guard (previous.memberRequests?[request] ?? previous.selectedMemberID) == selectedMemberID else { throw RemoteHTTPError(409, "다른 초기화 대상에 사용한 requestID입니다. 대상이 다른 새 요청에는 새 requestID를 사용해주세요.") }
                return try await receipt(previous, for: request)
            }
            guard group.leaderMemberID == nil || group.isLeader(callerMember.id) else { throw RemoteHTTPError(403, "그룹 초기화는 그룹장만 요청할 수 있습니다.") }
            let members: [SessionGroupMember]
            if let selectedMemberID {
                guard let member = group.members.first(where: { $0.id == selectedMemberID }) else { throw RemoteHTTPError(404, "이 그룹에서 지정한 구성원을 찾지 못했습니다.") }
                members = [member]
            } else { members = group.members.filter { $0.id != callerMember.id } + [callerMember] }
            guard group.leaderMemberID == nil || members.allSatisfy({ group.canManage(callerMember.id, member: $0.id) }) else { throw RemoteHTTPError(403, "현재 그룹장이 초기화할 수 있는 구성원을 선택해주세요.") }
            if let selectedMemberID, let index = jobs.firstIndex(where: {
                $0.groupID == groupID && !$0.done && $0.targets.contains(where: { $0.memberID == selectedMemberID })
            }) {
                jobs[index].memberRequests = jobs[index].memberRequests ?? [:]
                jobs[index].memberRequests?[request] = selectedMemberID
                try saveGroupClears(jobs)
                return try await receipt(jobs[index], for: request)
            }
            if selectedMemberID == nil, let active = jobs.first(where: { $0.groupID == groupID && !$0.done }) {
                throw RemoteHTTPError(409, "기존 초기화가 끝나면 그룹 전체를 초기화할 수 있습니다. 진행 중인 요청: " + active.id.uuidString,
                                      diagnostics: ["requestID": active.id.uuidString, "nextTool": "get_group_clear_status"])
            }
            try makeRoomForGroupClear(&jobs)
            let job = SessionGroupClearOperation(id: request, groupID: groupID, callerMemberID: callerMember.id,
                targets: members.map { member in
                    let target = SessionGroupClearTarget(member: member, live: SessionGroupMatching.connection(member, in: observed))
                    // A new status attempt may finish an uncertain write, never repeat it.
                    if let previous = latestMemberClear(groupID: groupID, memberID: member.id)?.target,
                       previous.phase == "needs_review", previous.runtimeID == target.runtimeID, previous.pid == target.pid,
                       previous.started == target.started, previous.tty == target.tty, previous.savedID == target.savedID {
                        var resume = previous
                        resume.phase = "issued"; resume.identityAttempts = 0; resume.retryModelAt = nil
                        resume.retryLeaderClearIfUnchanged = previous.afterID == nil && member.agent == .codex && group.isLeader(member.id) && member.id == callerMember.id
                        return resume
                    }
                    return target
                }, selectedMemberID: selectedMemberID)
            jobs.append(job); try saveGroupClears(jobs); scheduleGroupClears()
            return try await receipt(job, for: request)
        case "reconnect_group_member", "send_group_message", "ask_group_question", "reply_group_question":
            guard let groupID = (object["groupID"] as? String).flatMap(UUID.init(uuidString:)),
                  let memberID = (object["memberID"] as? String).flatMap(UUID.init(uuidString:)) else {
                throw RemoteHTTPError(400, "그룹 ID와 구성원 ID를 지정해주세요.")
            }
            if tool == "reconnect_group_member" { return try await reconnectGroupMember(object, groupID: groupID, memberID: memberID) }
            guard let text = object["text"] as? String else { throw RemoteHTTPError(400, "메시지 내용을 지정해주세요.") }
            if tool == "send_group_message", try GroupWaitRequest.flag(object,"asTask") {
                guard object["priority"] == nil else { throw RemoteHTTPError(400, "priority는 일반 메시지 전달에 지정해주세요.") }
                let (group, leader) = try await groupMailboxCaller(object, groupID:groupID, verified:true)
                guard group.isLeader(leader.id), object["supersedes"] == nil else { throw RemoteHTTPError(403,"지시는 그룹장이 직속 구성원에게 보내세요. 메시지 대체와 함께 사용할 수 없습니다.") }
                var assignment = object
                assignment["tool"] = "assign_group_task"
                assignment["task"] = text
                assignment["requestID"] = object["messageID"]
                return try await mcpAction(assignment)
            }
            return try await enqueueGroupMessage(object, groupID: groupID, memberID: memberID, text: text,
                kind: tool == "ask_group_question" ? .question : tool == "reply_group_question" ? .reply : .message)
        case "wait_group_dependencies", "update_group_wait", "complete_group_task":
            return try await groupWaitAction(tool, object: object)
        case "get_group_member_terminal":
            return try await groupTerminalEvidence(object)
        case "get_group_messages", "ack_group_messages":
            guard let groupID = (object["groupID"] as? String).flatMap(UUID.init(uuidString:)) else { throw RemoteHTTPError(400, "그룹 ID를 지정해주세요.") }
            if tool == "ack_group_messages" {
                let (_, caller) = try await groupMailboxCaller(object, groupID: groupID)
                guard let strings = object["messageIDs"] as? [String] else { throw RemoteHTTPError(400, "수신 확인할 messageIDs를 지정해주세요.") }
                let ids = strings.compactMap(UUID.init(uuidString:))
                guard ids.count == strings.count else { throw RemoteHTTPError(400, "메시지 ID는 UUID여야 합니다.") }
                try groupMailbox().acknowledge(ids, groupID: groupID, recipientID: caller.id)
                try applyGroupMessageAcknowledgements(ids)
                scheduleGroupMailboxDelivery()
                return ["acknowledged": true, "messageIDs": strings, "message": "수신 확인을 저장했습니다."]
            }
            let group: SessionGroup, mailbox: SessionGroupMember
            if let memberID = try GroupWaitRequest.uuid(object, "mailboxMemberID") {
                (group, mailbox, _) = try await groupEvidenceTarget(object, groupID: groupID, memberID: memberID)
            } else {
                (group, mailbox) = try await groupMailboxCaller(object, groupID: groupID)
            }
            func integer(_ name: String, fallback: Int64) throws -> Int64 {
                guard let raw = object[name] else { return fallback }
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite, number.doubleValue >= 0, number.doubleValue < Double(Int64.max),
                      number.doubleValue == Double(number.int64Value) else { throw RemoteHTTPError(400, "조회 페이지는 음수가 아닌 정수로 지정해주세요.") }
                return number.int64Value
            }
            let after = try integer("afterSequence", fallback: 0), limit = Int(try integer("limit", fallback: 50))
            let direction = object["direction"] as? String ?? "inbox"
            guard (1...50).contains(limit), ["inbox", "outbox"].contains(direction),
                  object["direction"] == nil || object["direction"] is String,
                  object["includeAcknowledged"] == nil || (object["includeAcknowledged"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true else { throw RemoteHTTPError(400, "조회 방향·페이지 범위를 확인해주세요.") }
            let priority = try Self.mailboxPriority(object)
            let category = (object["category"] as? String).flatMap(SessionGroupMessage.Category.init(rawValue:))
            guard category != nil || object["category"] == nil else { throw RemoteHTTPError(400, "category는 message 또는 permissionRequest로 지정해주세요.") }
            if try GroupWaitRequest.flag(object, "deliveryOrder") {
                guard direction == "inbox", object["afterSequence"] == nil, object["messageID"] == nil,
                      priority == nil, category == nil, try !GroupWaitRequest.flag(object, "unansweredOnly"),
                      try !GroupWaitRequest.flag(object, "includeAcknowledged") else {
                    throw RemoteHTTPError(400, "전달 대기열은 수신함에서 limit와 offset으로 조회해주세요.")
                }
                let offset = try integer("offset", fallback: 0)
                let rows = try groupMailbox().deliveryQueue(group: groupID, recipient: mailbox.id, limit: limit + 1, offset: offset)
                let page = rows.prefix(limit).enumerated().map { index, item -> JSONObject in
                    var value = item.json
                    value["deliveryPosition"] = offset + Int64(index) + 1
                    if item.lastResult == "not_started" {
                        value["nextAttemptAt"] = InternetTimestamp.shared.string(from: item.nextAttemptAt)
                    }
                    return value
                }
                return ["groupID": groupID.uuidString, "memberID": mailbox.id.uuidString, "messages": page,
                        "direction": direction, "deliveryOrder": true, "hasMore": rows.count > limit,
                        "nextOffset": rows.count > limit ? offset + Int64(limit) as Any : NSNull()]
            }
            guard object["offset"] == nil else { throw RemoteHTTPError(400, "offset은 deliveryOrder=true에 사용하세요.") }
            if let id = try GroupWaitRequest.uuid(object, "messageID") {
                guard let message = try groupMailbox().message(id), message.groupID == groupID,
                      (direction == "outbox" || !message.inboxDeleted),
                      (direction == "outbox" ? message.senderID : message.recipientID) == mailbox.id,
                      priority == nil || priority == message.priority, category == nil || category == message.category else { throw RemoteHTTPError(404, "지정한 수신함·발신함에 해당 메시지가 없습니다.") }
                return ["memberID": mailbox.id.uuidString, "messages": [message.json], "hasMore": false, "direction": direction, "groupID": groupID.uuidString]
            }
            let unanswered = try GroupWaitRequest.flag(object, "unansweredOnly")
            guard !unanswered || direction == "inbox" else { throw RemoteHTTPError(400, "미응답 질문은 수신함에서 조회해주세요.") }
            var permissionSources: [String] = []
            if unanswered, category != .message {
                let state = try groupOrchestration()
                for member in group.members where group.canDirect(mailbox.id, worker: member.id) {
                    guard let task = state.current(groupID: groupID, workerMemberID: member.id),
                          task.parentMemberID == mailbox.id, task.isDelivered, task.status == .working,
                          let question = task.question, question.isPermission, let source = task.questionSource,
                          savedReply("terminalChoice:\(task.workerSessionID):\(question.terminalID)")?.canRetry != false else { continue }
                    permissionSources.append(source)
                }
            }
            let messages = try unanswered ? groupMailbox().pendingReplies(group: groupID, member: mailbox.id, senders: group.members.map(\.id), after: after, limit: limit + 1, priority: priority, category: category, permissionSources: permissionSources) : groupMailbox().list(groupID: groupID, memberID: mailbox.id, outbox: direction == "outbox",
                includeAcknowledged: object["includeAcknowledged"] as? Bool == true, after: after, limit: limit + 1, priority: priority, category: category)
            let page = Array(messages.prefix(limit))
            return ["groupID": groupID.uuidString, "memberID": mailbox.id.uuidString, "messages": page.map(\.json),
                    "hasMore": messages.count > limit, "nextAfterSequence": page.last?.sequence as Any? ?? NSNull(),
                    "networkRequired": false, "transport": "local_mailbox",
                    "message": "메시지를 조회했습니다."]
        case "get_session_groups":
            let observed = try await sessionGroupSessions()
            let (caller, attribution) = try await sessionGroupCaller(object, observed: observed, recovery: true)
            let groups = try SessionGroupStore(directory: paths.directory).load()
            let matching = groups.compactMap { group in recoveryMember(in: group, caller: caller, observed: observed).map { (group, $0) } }
            let modelSettings = await groupModelSettings(matching.map { $0.0 }, observed: observed)
            let output: [JSONObject] = matching.map { group, callerMember in
                let warnings = SessionGroupMatching.identityWarnings(group, live: observed)
                let members: [JSONObject] = group.members.map { member in
                    let live = SessionGroupMatching.match(member, in: observed)
                    let unresolved = live == nil ? SessionGroupMatching.connection(member, in: observed) : nil
                    return ["id": member.id.uuidString, "agent": member.agent.rawValue, "title": member.nickname ?? member.title, "role": member.role as Any? ?? NSNull(),
                            "cwd": member.cwd, "conversationID": member.conversationID,
                            "providerHome": member.providerHome as Any? ?? NSNull(), "connected": live != nil,
                            "connectionState": live != nil ? "verified" : SessionGroupMatching.connection(member, in: observed) != nil ? "identity_unverified" : "disconnected",
                            "reconnectBlockedReason": unresolved.flatMap { $0.session.agent == .codex ? Self.missingCodexGroupIdentity : nil } as Any? ?? NSNull(),
                            "messagingName": (warnings[member.id] == nil ? live?.messagingName : nil) as Any? ?? NSNull(),
                            "identityWarning": warnings[member.id] as Any? ?? NSNull(), "tty": live?.session.tty as Any? ?? NSNull(),
                            "model": live.flatMap { modelSettings[$0.id]?.model } as Any? ?? NSNull(),
                            "reasoningEffort": live.flatMap { modelSettings[$0.id]?.reasoningEffort } as Any? ?? NSNull(),
                            "modelSettingsSource": live.flatMap { modelSettings[$0.id]?.source } as Any? ?? NSNull(),
                            "modelSettingsRecordedAt": live.flatMap { modelSettings[$0.id]?.recordedAt }.map { InternetTimestamp.shared.string(from: $0) } as Any? ?? NSNull(),
                            "isCaller": member.id == callerMember.id, "sameAgent": member.agent == caller.session.agent,
                            "canAskQuestion": member.id != callerMember.id && Self.canAddressGroupMember(member, live: live) && UUID(uuidString: callerMember.conversationID) != nil && groupMemberIsCaller(callerMember, in: group, caller: caller, observed: observed),
                            "canReconnect": canReconnectGroupMember(member, group: group, caller: caller, callerMember: callerMember, observed: observed),
                            "isLeader": group.isLeader(member.id),
                            "parentMemberIDs": group.parentIDs(of: member.id).map(\.uuidString),
                            "parentMemberID": group.parentID(of: member.id)?.uuidString as Any? ?? NSNull()]
                }
                return ["id": group.id.uuidString, "name": group.name, "members": members,
                        "subgroupParentID": group.subgroupParentID?.uuidString as Any? ?? NSNull(), "leaderMemberIDs": group.leaderMemberIDs.map(\.uuidString),
                        "leaderMemberID": group.leaderMemberID?.uuidString as Any? ?? NSNull()]
            }
            if output.isEmpty, caller.session.agent == .claude {
                let reason = groups.isEmpty ? "no_local_groups" : caller.conversationID == nil ? "unverified_conversation" : "no_matching_member"
                let detail: String
                switch reason {
                case "no_local_groups": detail = "이 Mac에 저장된 그룹이 없습니다. 원래 Mac에서 그룹을 포함한 세션 프로필을 가져와 복원해주세요."
                case "unverified_conversation": detail = "현재 Claude 프로세스의 대화 UUID를 등록 파일에서 확인할 수 없습니다."
                default: detail = "현재 Claude 대화와 일치하는 그룹 구성원이 없습니다. 새 대화 UUID로 시작했다면 AutoApprove의 세션 그룹 창에서 기존 구성원의 ‘새 대화로 교체…’를 열고 현재 Claude 탭을 선택해주세요."
                }
                return ["groups": output, "agent": "claude", "attribution": attribution, "transport": "local_terminal",
                        "networkRequired": false, "reason": reason, "message": detail]
            }
            if let child = caller.codexGroupDelegate?.threadID {
                return ["groups": output, "agent": "codex", "attribution": attribution, "transport": "local_terminal", "networkRequired": false,
                        "callerConversationID": child.uuidString.lowercased(), "actingAsConversationID": caller.conversationID ?? "",
                        "message": output.isEmpty ? "원래 Codex 대화가 속한 그룹이 없습니다." : "원래 구성원 명의로 사용할 수 있는 그룹입니다. 후속 호출의 conversationID는 생략하세요."]
            }
            return ["groups": output, "agent": caller.session.agent.rawValue, "attribution": attribution,
                    "transport": "local_terminal", "networkRequired": false,
                    "message": "현재 세션의 그룹을 조회했습니다."]
        case "get_group_status":
            let mailboxView = object["mailboxView"] ?? "full"
            guard let view = mailboxView as? String, ["full", "summary"].contains(view) else {
                throw RemoteHTTPError(400, "mailboxView는 full 또는 summary여야 합니다.")
            }
            guard let reportView = (object["reportView"] ?? "full") as? String, ["full", "compact"].contains(reportView) else {
                throw RemoteHTTPError(400, "reportView는 full 또는 compact여야 합니다.")
            }
            let observed = try await sessionGroupSessions()
            let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
            let groups = try SessionGroupStore(directory: paths.directory).load()
            let visibleGroups = groups.filter { group in group.members.contains { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) } }
            guard let mode = (object["view"] ?? "full") as? String, ["overview","full"].contains(mode) else { throw RemoteHTTPError(400,"view는 overview 또는 full이어야 합니다.") }
            async let screens: Void = refreshGroupStatusScreens(visibleGroups, observed: observed)
            // Overview already has terminal counts and the monitor's conversation-scoped inventory.
            // A cold or unavailable provider must not hold up a quick status check.
            async let inventory: Void = mode == "full" ? refreshGroupStatusJobs(visibleGroups, observed: observed) : ()
            let modelSettings = await groupModelSettings(visibleGroups, observed: observed)
            _ = await (screens, inventory)
            let state = try groupOrchestration()
            let latestGroups = try SessionGroupStore(directory: paths.directory).load()
            guard visibleGroups.allSatisfy({ old in latestGroups.contains(where: { $0.id == old.id && $0.sameMembership(as: old) }) }) else {
                throw RemoteHTTPError(409, "조회 중 그룹 연결이 바뀌었습니다. 다시 확인해주세요.")
            }
            let summaries = try visibleGroups.map { try groupOverview($0,observed:observed,models:modelSettings,state:state) }
            if mode == "overview" { return ["groups":summaries] }
            var supplementalByGroup: [UUID:[UUID:JSONObject]] = [:]
            for summary in summaries {
                guard let gid = (summary["id"] as? String).flatMap(UUID.init(uuidString:)), let rows = summary["members"] as? [JSONObject] else { continue }
                for row in rows where row["phase"] as? String == "waitingOnBackground" || row["terminalPhase"] != nil || row["approvalRouting"] != nil {
                    if let mid = (row["id"] as? String).flatMap(UUID.init(uuidString:)) { supplementalByGroup[gid,default:[:]][mid] = row }
                }
            }
            let includeGraph = try GroupWaitRequest.flag(object, "includeWaitGraph")
            let output: [JSONObject] = try groups.compactMap { group in
                guard let callerMember = group.members.first(where: { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }) else { return nil }
                let warnings = SessionGroupMatching.identityWarnings(group, live: observed)
                let members: [JSONObject] = group.treeOrder.map { entry in
                    let member = entry.member, live = SessionGroupMatching.match(member, in: observed)
                    let phase = live.flatMap { row in sessions[row.id].map { groupDisplayPhase($0, observation: row) } }
                    var result: JSONObject = ["id": member.id.uuidString, "agent": member.agent.rawValue, "title": member.nickname ?? member.title, "role": member.role as Any? ?? NSNull(), "cwd": member.cwd,
                            "identityWarning": warnings[member.id] as Any? ?? NSNull(), "tty": live?.session.tty as Any? ?? NSNull(),
                            "claudeStatus": live?.claudeRegisteredStatus as Any? ?? NSNull(),
                            "model": live.flatMap { modelSettings[$0.id]?.model } as Any? ?? NSNull(),
                            "reasoningEffort": live.flatMap { modelSettings[$0.id]?.reasoningEffort } as Any? ?? NSNull(),
                            "modelSettingsSource": live.flatMap { modelSettings[$0.id]?.source } as Any? ?? NSNull(),
                            "modelSettingsRecordedAt": live.flatMap { modelSettings[$0.id]?.recordedAt }.map { InternetTimestamp.shared.string(from: $0) } as Any? ?? NSNull(),
                            "depth": entry.depth, "isLeader": group.isLeader(member.id), "isCaller": member.id == callerMember.id,
                            "parentMemberIDs": group.parentIDs(of: member.id).map(\.uuidString),
                            "parentMemberID": group.parentID(of: member.id)?.uuidString as Any? ?? NSNull(),
                            "connected": live != nil, "phase": phase?.rawValue as Any? ?? NSNull(),
                            "connectionState": live != nil ? "verified" : SessionGroupMatching.connection(member, in: observed) != nil ? "identity_unverified" : "disconnected",
                            "canReconnect": canReconnectGroupMember(member, group: group, caller: caller, callerMember: callerMember, observed: observed),
                            "canAskQuestion": member.id != callerMember.id && Self.canAddressGroupMember(member, live: live) && UUID(uuidString: callerMember.conversationID) != nil,
                            "canAssign": group.canDirect(callerMember.id, worker: member.id),
                            "task": groupTaskJSON(state.current(groupID: group.id, workerMemberID: member.id))]
                    if let summary = supplementalByGroup[group.id]?[member.id] {
                        for key in ["phase","terminalPhase","taskStatus","assignmentStatus","backgroundRunning","backgroundJobs","approvalRouting"] where summary[key] != nil {
                            result[key] = summary[key]
                        }
                    }
                    return result
                }
                let reports = state.undelivered.filter { $0.groupID == group.id && $0.parentMemberID == callerMember.id }
                var tasksByWorker: [String: JSONObject] = [:]
                if reportView == "compact" && !reports.isEmpty {
                    for member in members {
                        if let worker = member["id"] as? String, let task = member["task"] as? JSONObject {
                            tasksByWorker[worker] = task
                        }
                    }
                }
                let waits = try groupMailbox().visibleWaits(group.id)
                var result: JSONObject = ["id": group.id.uuidString, "name": group.name, "members": members,
                        "leaderMemberIDs": group.leaderMemberIDs.map(\.uuidString),
                        "leaderMemberID": group.leaderMemberID?.uuidString as Any? ?? NSNull(),
                        "callerMemberID": callerMember.id.uuidString,
                        "waits": waits.map(\.json),
                        "mailbox": groupMailboxSummary(groupID: group.id, memberID: callerMember.id, summary: view == "summary"),
                        "reports": reports.map { $0.statusReport(currentTasks: tasksByWorker) }]
                if includeGraph { result["waitGraph"] = SessionGroupMailbox.diagram(waits) }
                return result
            }
            return ["groups": output, "agent": caller.session.agent.rawValue, "attribution": attribution,
                    "message": "그룹 상태를 조회했습니다."]
        case "set_group_message_priority":
            guard let groupID = try GroupWaitRequest.uuid(object,"groupID"), let id = try GroupWaitRequest.uuid(object,"messageID"),
                  let priority = try Self.mailboxPriority(object) else { throw RemoteHTTPError(400, "groupID, messageID, priority를 지정해주세요.") }
            let (group, leader) = try await groupMailboxCaller(object, groupID: groupID, verified: true)
            guard group.isLeader(leader.id) else { throw RemoteHTTPError(403, "그룹장만 수신함 우선순위를 변경할 수 있습니다.") }
            let item = try groupMailbox().setPriority(priority, id: id, group: groupID, recipient: leader.id)
            scheduleGroupMailboxDelivery()
            return item.json
        case "manage_group_inbox":
            guard let gid = try GroupWaitRequest.uuid(object, "groupID"), let member = try GroupWaitRequest.uuid(object, "memberID"),
                  let raw = object["action"] as? String,
                  let action = SessionGroupMailbox.InboxAction(rawValue: raw) else {
                throw RemoteHTTPError(400, "groupID, memberID, messageID와 action을 지정해주세요.")
            }
            let (group, leader) = try await groupMailboxCaller(object, groupID: gid, verified: true)
            guard group.members.contains(where: { $0.id == member }), group.canManage(leader.id, member: member) else {
                throw RemoteHTTPError(403, "담당 그룹장만 구성원의 수신함을 관리할 수 있습니다.")
            }
            let before = try GroupWaitRequest.uuid(object, "beforeMessageID")
            guard action == .move || before == nil, (action == .edit ? object["text"] is String : object["text"] == nil) else {
                throw RemoteHTTPError(400, "edit에는 text를, move에는 선택적으로 beforeMessageID를 지정해주세요.")
            }
            let revision = object["expectedRevision"] as? NSNumber
            if object["expectedRevision"] != nil {
                guard let revision, CFGetTypeID(revision) != CFBooleanGetTypeID(), revision.intValue >= 0,
                      revision.doubleValue == Double(revision.intValue) else { throw RemoteHTTPError(400, "expectedRevision은 음수가 아닌 정수여야 합니다.") }
            }
            let ids: [UUID]
            if let id = try GroupWaitRequest.uuid(object, "messageID"), object["messageIDs"] == nil {
                ids = [id]
            } else {
                guard object["messageID"] == nil, action == .cancel || action == .delete, revision == nil else {
                    throw RemoteHTTPError(400, "단일 messageID 또는 일괄 취소·삭제할 messageIDs를 지정해주세요.")
                }
                ids = try Self.queueMessageIDs(object, key: "messageIDs")
            }
            guard activeGroupMailboxMessages.isDisjoint(with: ids) else { throw RemoteHTTPError(409, "이 메시지의 전달이 진행 중입니다.") }
            let items = try groupMailbox().manageInbox(group: gid, recipient: member, leader: leader.id, ids: ids, action: action,
                                                  text: object["text"] as? String, before: before, expectedRevision: revision?.intValue)
            scheduleGroupMailboxDelivery()
            if object["messageID"] != nil, let item = items.first { return item.json }
            return ["action": action.rawValue, "memberID": member.uuidString, "messageIDs": ids.map(\.uuidString), "count": ids.count]
        case "cancel_group_messages":
            guard let group = try GroupWaitRequest.uuid(object, "groupID"), let member = try GroupWaitRequest.uuid(object, "memberID") else {
                throw RemoteHTTPError(400, "그룹과 수신자 ID를 지정해주세요.")
            }
            let (_, caller) = try await groupMailboxCaller(object, groupID: group, verified: true)
            let ids = try Self.queueMessageIDs(object, key: "messageIDs")
            let box = try groupMailbox()
            try box.transaction { try box.retireQueued(ids, group: group, sender: caller.id, recipient: member, replacement: nil) }
            scheduleGroupMailboxDelivery()
            return ["cancelled": ids.map(\.uuidString)]
        case "get_group_member_goal", "manage_group_member_goal":
            return try await groupMemberGoal(object, modifying: tool == "manage_group_member_goal")
        case "manage_group_task":
            return try await manageGroupTask(object)
        case "retry_group_submission":
            return try await retryGroupSubmission(object)
        case "interrupt_group_task":
            return try await interruptGroupTask(object)
        case "interrupt_group_member":
            return try await interruptGroupMember(object)
        case "assign_group_tasks":
            guard let items = object["assignments"] as? [JSONObject], (1...16).contains(items.count),
                  let group = try GroupWaitRequest.uuid(object, "groupID") else { throw RemoteHTTPError(400, "그룹과 1~16건의 배정을 지정해주세요.") }
            var seen = Set<UUID>()
            for item in items {
                guard let id = try GroupWaitRequest.uuid(item, "memberID"), seen.insert(id).inserted,
                      (item["task"] ?? object["task"]) is String else { throw RemoteHTTPError(400, "각 배정에는 고유한 구성원과 작업이 필요합니다.") }
            }
            var batch: [SessionGroupLiveSession]?
            var results: [JSONObject] = []
            for item in items {
                try Task.checkCancellation()
                var params = object
                params["tool"] = "assign_group_task"; params["groupID"] = group.uuidString
                params["task"] = item["task"] ?? object["task"]; params["memberID"] = item["memberID"]
                params["permissionPriority"] = item["permissionPriority"] ?? object["permissionPriority"]
                params["workScope"] = item["workScope"]
                params["allowScopeConflict"] = item["allowScopeConflict"]
                params["requestID"] = item["requestID"]
                do {
                    if batch == nil { batch = try await sessionGroupSessions() }
                    results.append(try await performGroupMCPAction(params, queuedID: nil, batchSessions: batch))
                }
                catch {
                    var failure: JSONObject = ["workerMemberID": item["memberID"]!, "error": error.localizedDescription]
                    if let detail = (error as? RemoteHTTPError)?.diagnostics { failure["detail"] = detail }
                    results.append(failure)
                }
            }
            return ["results": results]
        case "list_group_background_jobs", "stop_group_background_job":
            return try await groupBackgroundAction(object,stop:tool == "stop_group_background_job")
        case "watch_group_events", "explain_group_delivery":
            return try await groupObservation(tool, object)
        case "clear_group_composer":
            return try await clearGroupComposer(object)
        case "replace_group_task", "assign_group_task":
            guard let groupID = (object["groupID"] as? String).flatMap(UUID.init(uuidString:)),
                  let memberID = (object["memberID"] as? String).flatMap(UUID.init(uuidString:)),
                  let raw = object["task"] as? String else { throw RemoteHTTPError(400, "그룹 ID, 구성원 ID와 작업 내용을 지정해주세요.") }
            let queueRevision = messageClearRevisions[groupID]
            try validateMessageQueue(groupID, revision: queueRevision)
            let permissionPriority = try Self.mailboxPriority(object, key: "permissionPriority") ?? .urgent
            let task = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty, task.count <= SessionGroupOrchestration.maximumTaskLength, !task.contains("\0") else {
                throw RemoteHTTPError(400, "작업 내용은 1~\(SessionGroupOrchestration.maximumTaskLength)자로 지정해주세요.")
            }
            if let prefix = SessionGroupOrchestration.commandPrefix(task) {
                throw RemoteHTTPError(400, "작업 내용은 작업자 터미널에 그대로 입력되므로 '\(prefix)'로 시작할 수 없습니다. 거절된 첫 구절: \(String(task.prefix(60))). 수행할 작업을 설명하는 문장으로 시작하세요.")
            }
            let requestID = try GroupWaitRequest.uuid(object, "requestID")
            let replacing = tool == "replace_group_task"
            if replacing {
                _ = try await groupEvidenceTarget(object, groupID: groupID, memberID: memberID)
                guard requestID != nil, try GroupWaitRequest.uuid(object, "taskID") != nil else { throw RemoteHTTPError(400, "taskID와 requestID가 필요합니다.") }
            }
            let after = try GroupWaitRequest.uuid(object, "afterTaskID")
            if after != nil { _ = try await groupMailboxCaller(object, groupID: groupID, verified: true) }
            let observed: [SessionGroupLiveSession]
            if let batchSessions { observed = batchSessions } else { observed = try await sessionGroupSessions() }
            let (group, caller, callerMember, target) = try await directedGroupMembers(object, groupID: groupID, memberID: memberID, observed: observed)
            let replacementID = replacing ? try GroupWaitRequest.uuid(object, "taskID") : nil
            let allowConflict = try GroupWaitRequest.flag(object, "allowScopeConflict")
            var scope: String?
            if let raw = object["workScope"] {
                guard let text = raw as? String, text.count <= 256,
                      !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw RemoteHTTPError(400,"작업 소유 범위를 확인해주세요.") }
                scope = text.trimmingCharacters(in: .whitespaces)
                guard scope != "" else { throw RemoteHTTPError(400,"작업 소유 범위가 비었습니다.") }
            }
            if let requestID, let prior = try groupOrchestration().assignments.first(where: { $0.id == requestID }) {
                guard prior.groupID == groupID, prior.workerMemberID == memberID, prior.parentMemberID == callerMember.id,
                      prior.replacesTaskID == (tool == "replace_group_task" ? try GroupWaitRequest.uuid(object, "taskID") : nil),
                      prior.task == task, (prior.permissionPriority ?? .urgent) == permissionPriority, (tool == "replace_group_task" || prior.workScope == (object["workScope"] as? String)?.trimmingCharacters(in: .whitespaces)) else {
                    throw RemoteHTTPError(409, "같은 requestID의 배정 내용이 다릅니다.")
                }
                return ["taskID": requestID.uuidString, "workerMemberID": memberID.uuidString, "alreadyRecorded": true,
                        "delivery": prior.deliveryError ?? (prior.codexQueueReceipt != nil ? "queued" : prior.isDelivered ? "sent" : "pending")]
            }
            let initial = try groupOrchestration()
            let prior = initial.current(groupID: groupID, workerMemberID: memberID)
            if let prior, prior.status == .working, prior.parentMemberID != callerMember.id {
                throw Self.taskOwnershipConflict(prior)
            }
            let clear = clearForAssignment(groupID: groupID, member: target)
            let connected = SessionGroupMatching.match(target, in: observed)
            let existing = requestID.flatMap { id in initial.queue?.first { $0.assignment.id == id } }
            let hasQueue = initial.queue?.contains { $0.assignment.groupID == groupID && $0.assignment.workerMemberID == memberID } == true
            if queuedID == nil && (clear != nil || after != nil || existing != nil || hasQueue) {
                if after != nil && (replacing || requestID == nil || !group.isLeader(callerMember.id) || scope != nil || object["allowScopeConflict"] != nil) {
                    throw RemoteHTTPError(400,"후속 배정에는 그룹장과 requestID가 필요합니다. 작업 범위 옵션은 지원하지 않습니다.")
                }
                let id = requestID ?? UUID()
                if let existing {
                    let stored = existing.assignment
                    guard stored.groupID == groupID, stored.workerMemberID == memberID, stored.parentMemberID == callerMember.id,
                          stored.task == task, existing.after == after, stored.replacesTaskID == replacementID, (replacing || stored.workScope == scope),
                          (existing.allowScopeConflict ?? false) == allowConflict, (stored.permissionPriority ?? .urgent) == permissionPriority
                    else { throw RemoteHTTPError(409,"같은 requestID의 예약이 다릅니다.") }
                    return queuedAssignmentReceipt(existing, repeated: true)
                }
                guard let runtime = clear?.target.runtimeID ?? connected?.id ?? target.runtimeID,
                      let parent = callerMember.runtimeID ?? (caller.session.pid > 0 ? caller.id : nil),
                      let parentID = UUID(uuidString: callerMember.conversationID),
                      let workerID = UUID(uuidString: clear?.target.beforeID ?? connected?.conversationID ?? target.conversationID)
                else { throw RemoteHTTPError(409,"예약할 구성원의 원래 연결을 확인해주세요.") }
                if let after {
                    guard initial.assignments.contains(where: { $0.id == after && $0.groupID == groupID && $0.status != .superseded }) ||
                          initial.queue?.contains(where: { $0.assignment.id == after && $0.assignment.groupID == groupID }) == true
                    else { throw RemoteHTTPError(409,"같은 그룹의 선행 작업을 확인해주세요.") }
                }
                if replacing {
                    guard let prior, prior.id == replacementID, prior.parentMemberID == callerMember.id, prior.workerSessionID == runtime,
                          prior.canReplace, prior.deliveryError != "unknown" else { throw RemoteHTTPError(409,"교체할 원래 배정을 확인해주세요.") }
                }
                var next = SessionGroupAssignment(id: id, groupID: groupID, workerMemberID: memberID, parentMemberID: callerMember.id,
                    workerSessionID: runtime, parentSessionID: parent, task: task)
                next.workerConversationID = workerID.uuidString.lowercased()
                next.permissionPriority = permissionPriority
                next.workScope = replacing ? prior?.workScope : scope
                next.replacesTaskID = replacementID
                let item = SessionGroupOrchestration.Queued(assignment: next, parentConversation: parentID.uuidString.lowercased(),
                    after: after, waitingForClear: clear?.id, allowScopeConflict: allowConflict)
                var state = initial
                guard (state.queue?.count ?? 0) < SessionGroupOrchestration.limit else { throw RemoteHTTPError(409,"작업 예약 대기열이 가득 찼습니다.") }
                try validateMessageQueue(groupID, revision: queueRevision)
                state.queue = (state.queue ?? []) + [item]
                try saveGroupOrchestration(state)
                scheduleGroupDelivery()
                return queuedAssignmentReceipt(item)
            }
            guard let worker = connected, let current = sessions[worker.id] else {
                if let hold = assignmentHold(groupID: groupID, member: target, task: prior, replacing: replacing) { throw hold }
                throw RemoteHTTPError(409,"작업자의 원래 세션 연결을 확인해주세요.")
            }
            if let hold = assignmentHold(groupID: groupID, member: target, task: prior, replacing: replacing) { throw hold }
            var original: SessionGroupAssignment?
            if replacing {
                let expectedID = try GroupWaitRequest.uuid(object, "taskID")
                guard let old = try groupOrchestration().current(groupID: groupID, workerMemberID: memberID), old.id == expectedID else {
                    throw RemoteHTTPError(409, "교체할 작업이 현재 배정과 다릅니다. get_group_status에서 최신 taskID를 확인해주세요.",
                        diagnostics: ["delivery":"not_started"])
                }
                let clear = latestMemberClear(groupID: groupID, memberID: memberID)?.target
                let clearedAfterCompletion = old.completedAt != nil && clear?.phase == "completed" &&
                    clear?.runtimeID == worker.id && clear?.beforeID.lowercased() == old.workerConversationID?.lowercased() &&
                    clear?.afterID?.lowercased() == worker.conversationID?.lowercased()
                guard old.parentMemberID == callerMember.id, old.workerSessionID == worker.id,
                      old.workerConversationID == worker.conversationID || clearedAfterCompletion,
                      old.canReplace, old.deliveryError != "unknown", !snapshot.paused,
                      !groupWorkerActions.contains(worker.id) else { throw RemoteHTTPError(409, "원래 배정·대화 또는 진행 중인 전달을 확인해주세요.") }
                if !old.isDelivered, try groupMailbox().submittedAt(old.id) != nil {
                    throw RemoteHTTPError(409, "이전 작업 전송이 시작됐지만 결과가 불명입니다. 먼저 구성원 터미널을 확인해주세요.")
                }
                original = old
                if old.isDelivered && old.status == .working {
                    if old.interruptCheckpoint == nil {
                        let frame = try await remoteTerminal(sessionID: worker.id, realtime: true, textOnly: true, requireFresh: true)
                        if old.codexQueueReceipt != nil || !Self.groupComposerIdle(frame, agent: current.agent) {
                            _ = try await interruptGroupTask(object)
                        }
                    }
                    var idle = false
                    for attempt in 0..<5 {
                        if attempt > 0 { try await Task.sleep(for: .milliseconds(300)) }
                        let frame = try await remoteTerminal(sessionID: worker.id, realtime: true, textOnly: true, requireFresh: true)
                        if Self.groupComposerIdle(frame, agent: current.agent) { idle = true; break }
                    }
                    guard idle else { return ["stage":"awaitingStop","taskID":old.id.uuidString,"replacementSent":false] }
                }
            }
            guard groupWorkerActions.insert(worker.id).inserted else { throw RemoteHTTPError(409, "다른 요청이 이 구성원에게 전달 중입니다.") }
            defer { groupWorkerActions.remove(worker.id) }
            if let status = await claudeStatuses([current])[worker.id] {
                guard ClaudeSessionRegistration.acceptsPrompt(status) else {
                    throw RemoteHTTPError(409, "작업자가 대기 상태가 아닙니다. (Claude 상태: \(status)) 완료 보고를 받은 뒤 다시 지시하세요.")
                }
            } else {
                guard let latest = sessions[worker.id], ![.approval, .input, .ended].contains(latest.phase), latest.phase != .working || backgroundComposerReady(worker) else {
                    throw RemoteHTTPError(409, "작업자가 아직 작업 중이거나 응답을 기다리고 있습니다. 완료 보고를 받은 뒤 다시 지시하세요.")
                }
            }
            var assignment = SessionGroupAssignment(id: requestID ?? UUID(), groupID: group.id, workerMemberID: target.id, parentMemberID: callerMember.id,
                                                    workerSessionID: worker.id, parentSessionID: caller.id, task: task)
            assignment.workScope = scope
            assignment.permissionPriority = permissionPriority
            assignment.workerConversationID = worker.conversationID
            assignment.replacesTaskID = original?.id
            if let original { assignment.workScope = original.workScope }
            var state = try groupOrchestration()
            if let current = state.current(groupID: group.id, workerMemberID: target.id),
               current.status == .working, current.parentMemberID != callerMember.id {
                throw Self.taskOwnershipConflict(current)
            }
            if state.assignments.contains(where: { $0.id == assignment.id }) {
                throw RemoteHTTPError(409, "확인 중 같은 requestID가 다른 배정에 사용됐습니다.")
            }
            let conflicts = state.assignments.filter { assignment.workScope != nil && $0.workScope == assignment.workScope &&
                $0.groupID == groupID && $0.workerMemberID != memberID && $0.status == .working }.map { $0.workerMemberID.uuidString }
            if !conflicts.isEmpty && !allowConflict {
                throw RemoteHTTPError(409, "다른 구성원이 같은 작업 범위를 소유하고 있습니다: " + conflicts.joined(separator: ", "),
                    diagnostics: ["scopeConflicts": conflicts.joined(separator: ","), "delivery": "not_started"])
            }
            if let original {
                guard let latest = state.current(groupID: groupID, workerMemberID: memberID), latest.id == original.id,
                      latest.canReplace, latest.isDelivered == original.isDelivered else {
                    throw RemoteHTTPError(409, "교체할 작업이 바뀌었습니다.")
                }
                let (_, _, endpoint) = try await groupEvidenceTarget(object, groupID: groupID, memberID: memberID)
                guard endpoint?.id == worker.id, endpoint?.conversationID == worker.conversationID,
                      !snapshot.paused, !(await nativeUserInputHasPriority(worker.id, backgroundOnly: true)) else {
                    throw RemoteHTTPError(409, "작업자 연결이나 입력 상태가 바뀌었습니다.")
                }
                state = try groupOrchestration()
                guard state.current(groupID: groupID, workerMemberID: memberID)?.id == original.id,
                      state.current(groupID: groupID, workerMemberID: memberID)?.canReplace == true,
                      !state.assignments.contains(where: { $0.id == assignment.id }) else { throw RemoteHTTPError(409, "현재 배정이 바뀌었습니다.") }
            }
            if let queuedID, state.queue?.contains(where:{ $0.assignment.id == queuedID }) != true { throw RemoteHTTPError(409,"예약이 취소됐습니다.") }
            if let reserved = state.queue?.first(where:{ $0.assignment.id == assignment.id }) {
                guard queuedID == assignment.id, reserved.assignment.task == task, reserved.assignment.groupID == groupID, reserved.assignment.workerMemberID == memberID,
                      reserved.assignment.parentMemberID == callerMember.id, reserved.assignment.workerSessionID == worker.id,
                      UUID(uuidString: reserved.parentConversation) == caller.conversationID.flatMap(UUID.init(uuidString:)),
                      reserved.assignment.workerConversationID.flatMap(UUID.init(uuidString:)) == worker.conversationID.flatMap(UUID.init(uuidString:)), state.ready(reserved) else { throw RemoteHTTPError(409,"예약한 작업의 순서·대화·선행 조건을 확인해주세요.") }
            }
            try validateMessageQueue(groupID, revision: queueRevision)
            let previous = state.current(groupID: groupID, workerMemberID: memberID)
            if let hold = assignmentHold(groupID: groupID, member: target, task: previous, replacing: replacing) { throw hold }
            state.begin(assignment); try saveGroupOrchestration(state)
            var deliveryAccepted = false
            var queueSendStarted = false
            var queueReceipt: String?
            let approval = enableGroupWorkerApproval(worker.id)
            let approvalOwner = ownerID(worker.id) ?? worker.id
            let approvalRevision = automaticPreferenceRevision[approvalOwner]
            do {
                let prompt = SessionGroupOrchestration.taskMessage(assignment)
                func preflight() async throws -> String? {
                    var expected: String?
                    if original != nil {
                        let frame = try await self.remoteTerminal(sessionID: worker.id, realtime: true, textOnly: true, requireFresh: true)
                        guard Self.groupComposerIdle(frame, agent: current.agent), !self.snapshot.paused else {
                            throw RemoteHTTPError(409, "작업자의 빈 대기 입력창을 다시 확인해주세요.", diagnostics:["delivery":"not_started"])
                        }
                        expected = frame.screen
                    }
                    if current.agent == .claude, let channel = worker.claudePromptChannel {
                        let frame = try await self.remoteTerminal(sessionID: current.id, realtime: true, textOnly: true, requireFresh: true)
                        guard frame.inputReason == nil, !RemoteMessageReadiness.hasMenu(frame.screen, agent: .claude),
                              try await self.managedClaudeComposerReady(channel: channel, conversation: worker.conversationID, screen: frame.screen) else {
                            throw RemoteHTTPError(409, "Claude 입력창을 확인할 때까지 작업 전달을 기다립니다.", diagnostics: ["delivery": "not_started"])
                        }
                        expected = frame.screen
                    }
                    try self.validateMessageQueue(groupID, revision: queueRevision)
                    try self.verifyGroupDirection(groupID, caller: callerMember, target: target)
                    if let conversation = assignment.workerConversationID {
                        try self.groupMailbox().recordSubmission(assignment.id, conversation: conversation, prompt: prompt)
                    }
                    return expected
                }
                do {
                    try await sendGroupLine(current, text: prompt, groupTarget: worker, preflight: preflight)
                } catch let error as RemoteHTTPError where current.agent == .codex && current.terminal == .terminal &&
                    error.diagnostics?["delivery"] == "not_started" && error.diagnostics?["reason"] == "terminal_focus" {
                    guard let thread = worker.conversationID, let home = worker.providerHome else { throw error }
                    let destination: CodexReplyTarget
                    do {
                        destination = try await questionTransport.prepareQueue(current, thread)
                        guard destination.queueAvailable, destination.threadID == thread, destination.home == home else { throw error }
                        try await codexQueue.validate(destination, current.cwd)
                        let (_, _, parent, member, live, _) = try await groupDirectWorker(object, groupID: groupID, memberID: memberID)
                        guard parent.id == callerMember.id, member == target, live.id == worker.id,
                              live.conversationID == thread, live.providerHome == home else { throw GroupJobProvider.stale() }
                        let frame = try await remoteTerminal(sessionID: current.id, realtime: true, textOnly: true, requireFresh: true)
                        guard Self.groupComposerIdle(frame, agent: .codex), !(await nativeUserInputHasPriority(current.id, backgroundOnly: true)) else {
                            throw RemoteHTTPError(409, "대상 대화의 입력이 끝난 뒤 다시 배정해주세요.")
                        }
                        try validateCodexQueueSession(current, threadID: thread)
                        try validateMessageQueue(groupID, revision: queueRevision)
                        try verifyGroupDirection(groupID, caller: callerMember, target: target)
                        guard !snapshot.paused, sessions[current.id]?.pendingInTerminal == false, !automaticInputBusy(current.id),
                              !remoteInputSessions.contains(current.id), !sendingMessages.contains(current.id),
                              !changingGoals.contains(current.id), !codexAccountInputHeld(current.id),
                              try groupOrchestration().current(groupID: groupID, workerMemberID: memberID)?.id == assignment.id else {
                            throw RemoteHTTPError(409, "대상 대화나 현재 배정이 바뀌어 작업을 보내지 않았습니다.")
                        }
                    } catch { throw Self.beforeTerminalWrite(error) }
                    try Task.checkCancellation()
                    // Persist the reservation before IPC: a lost receipt or restart must not replay this write.
                    var reserved = try groupOrchestration()
                    reserved.recordUncertainAssignment(assignment.id)
                    try saveGroupOrchestration(reserved)
                    queueSendStarted = true
                    submittingGroupQueue[assignment.id] = groupID
                    sendingMessages.insert(current.id)
                    defer {
                        submittingGroupQueue.removeValue(forKey: assignment.id)
                        sendingMessages.remove(current.id)
                    }
                    do { queueReceipt = try await questionTransport.send(destination, prompt) }
                    catch {
                        if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" { throw error }
                        throw RemoteHTTPError(409, "Codex 대기열의 접수 결과를 확인하지 못했습니다. 같은 작업을 다시 보내기 전에 상태를 확인해주세요.",
                            diagnostics: ["delivery":"unknown"])
                    }
                }
                deliveryAccepted = true
                var latest = try groupOrchestration()
                latest.markDelivered(assignment.id, codexQueueReceipt: queueReceipt)
                try saveGroupOrchestration(latest)
            } catch {
                log(AuditEvent(sessionID: worker.id, summary: "세션 그룹 작업 \(assignment.shortID)",
                               outcome: "그룹 작업 전달 실패: " + error.localizedDescription,
                               source: "세션 그룹", tool: "assign_group_task"))
                let failure = error as? RemoteHTTPError
                var retain = (requestID != nil || queueSendStarted || deliveryAccepted) && failure?.diagnostics?["delivery"] != "not_started"
                if !retain, failure?.diagnostics?["delivery"] == "unknown",
                   (try? groupMailbox().submittedAt(assignment.id)) != nil,
                   let frame = try? await remoteTerminal(sessionID:worker.id,realtime:true,textOnly:true, requireFresh: true), frame.outputReason == nil {
                    retain = Self.matchesGroupDraft(SessionGroupOrchestration.taskMessage(assignment),screen:frame.screen,agent:current.agent)
                }
                if var latest = try? groupOrchestration() {
                    if retain {
                        latest.recordUncertainAssignment(assignment.id)
                    } else {
                        latest.cancel(assignment.id)
                        if let previous, messageClearRevisions[groupID] == queueRevision { latest.restoreAfterFailedReplacement(previous) }
                    }
                    try? saveGroupOrchestration(latest)
                }
                if approval.changed, approvalOwner == (ownerID(worker.id) ?? worker.id),
                   automaticPreferenceRevision[approvalOwner] == approvalRevision,
                   (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" {
                    try? setAutomatic(worker.id, enabled: false)
                }
                if retain, let failure, failure.diagnostics?["delivery"] == "unknown" {
                    var details = failure.diagnostics ?? [:]
                    details["taskID"] = assignment.id.uuidString
                    throw RemoteHTTPError(failure.status,failure.message,diagnostics:details)
                }
                throw error
            }
            if approval.changed {
                log(AuditEvent(sessionID: worker.id, summary: "세션 그룹 작업 \(assignment.shortID)", outcome: "그룹 작업 자동 승인 켬",
                               source: "세션 그룹", tool: "assign_group_task", request: task))
            }
            log(AuditEvent(sessionID: worker.id, summary: "세션 그룹 작업 \(assignment.shortID)", outcome: queueReceipt != nil ? "Codex 대기열 접수" : "그룹 작업 전달",
                           source: "세션 그룹", tool: "assign_group_task", request: task))
            scheduleGroupDelivery()
            return ["scopeConflicts": conflicts, "taskID": assignment.id.uuidString, "workerMemberID": target.id.uuidString, "automaticApproval": approval.rawValue,
                    "delivery": queueReceipt != nil ? "queued" : "sent",
                    "message": ((queueReceipt != nil ? "작업을 원래 Codex 대기열에 접수했습니다. " : "작업을 전달했습니다. ") + approval.message).trimmingCharacters(in: .whitespaces)]
        case "answer_group_question":
            guard let groupID = (object["groupID"] as? String).flatMap(UUID.init(uuidString:)),
                  let memberID = (object["memberID"] as? String).flatMap(UUID.init(uuidString:)),
                  let choice = (object["choice"] as? NSNumber).flatMap({ CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue }) else {
                throw RemoteHTTPError(400, "그룹 ID, 구성원 ID와 선택지 번호(choice)를 지정해주세요.")
            }
            if object["questionID"] != nil, (object["questionID"] as? String)?.isEmpty != false {
                throw RemoteHTTPError(400, "수신함에 표시된 questionID를 지정해주세요.")
            }
            let (group, _, callerMember, target, worker, current) = try await groupDirectWorker(object, groupID: groupID, memberID: memberID)
            guard groupWorkerActions.insert(worker.id).inserted else { throw RemoteHTTPError(409, "다른 요청이 이 구성원에게 전달 중입니다.") }
            defer { groupWorkerActions.remove(worker.id) }
            let task = try groupOrchestration().current(groupID: groupID, workerMemberID: memberID)
            guard let item = task, item.status == .working, item.isDelivered, item.parentMemberID == callerMember.id,
                  item.workerSessionID == worker.id, let question = item.question else {
                if current.phase == .approval {
                    let route = try groupApprovalRouting(group: group, member: target, session: current, frame: groupStatusScreen(current), task: task)
                    throw RemoteHTTPError(409, route["reason"] as? String ?? "위임 승인 상태를 확인해주세요.", diagnostics: route.compactMapValues { $0 as? String })
                }
                throw RemoteHTTPError(409, "이 구성원은 답을 기다리는 질문이 없습니다. get_group_status로 현재 상태를 확인해주세요.")
            }
            if let requested = object["questionID"] as? String, requested != question.id {
                throw RemoteHTTPError(409, "지정한 질문이 현재 요청과 다릅니다. 현재 질문과 선택지를 다시 확인해주세요.")
            }
            guard choice > 0, choice <= question.options.count, (object["choice"] as? NSNumber)?.doubleValue == Double(choice) else {
                throw RemoteHTTPError(400, "선택지 번호는 1~\(question.options.count) 중에서 지정해주세요.")
            }
            let basis = try GroupDeletionReview.basis(object, for: question, choice: choice - 1)
            // The worker must still be asking. A permission answer is the user's delegated approval.
            guard current.phase == (question.isPermission ? .approval : .input) else {
                var state = try groupOrchestration(); state.clearQuestion(item.id); try saveGroupOrchestration(state)
                throw RemoteHTTPError(409, "작업자가 더 이상 답을 기다리지 않습니다. get_group_status로 현재 상태를 확인해주세요.")
            }
            if question.isPermission, snapshot.paused {
                throw RemoteHTTPError(409, "자동 승인이 전체 일시정지 중이라 위임 승인을 하지 않습니다. 사용자가 재개한 뒤 다시 답하세요.")
            }
            let frame = try await remoteTerminal(sessionID: worker.id, realtime: true)
            func verifyCurrentQuestion() throws {
                try self.verifyGroupDirection(groupID, caller: callerMember, target: target, answeringCurrentTask: true)
                guard let latest = try self.groupOrchestration().current(groupID: groupID, workerMemberID: memberID),
                      latest.id == item.id, latest.status == .working, latest.isDelivered, latest.question?.id == question.id,
                      latest.parentMemberID == callerMember.id, latest.workerSessionID == worker.id else {
                    throw RemoteHTTPError(409, "작업 배정 또는 질문이 바뀌었습니다. 현재 질문을 확인해주세요.", diagnostics: ["delivery": "not_started"])
                }
                if question.isPermission {
                    guard let session = self.sessions[worker.id], session.phase == .approval,
                          let pending = self.delegablePermission(session, task: latest), question.matches(pending) else {
                        throw RemoteHTTPError(409, "승인 대상 또는 권한이 바뀌어 답하지 않았습니다.", diagnostics: ["delivery": "not_started"])
                    }
                }
            }
            try verifyCurrentQuestion()
            guard question.isPermission || frame.question.map(question.matches) == true else {
                var state = try groupOrchestration(); state.clearQuestion(item.id); try saveGroupOrchestration(state)
                throw RemoteHTTPError(409, "작업자의 질문이 바뀌어 답하지 않았습니다. 새 질문은 다시 보고됩니다.")
            }
            let answer = question.options[choice - 1]
            let deletionAudit = basis.map { basis -> AuditEvent in
                var event = AuditEvent(sessionID: worker.id, summary: "세션 그룹 작업 \(item.shortID)",
                    outcome: basis == "self" ? "그룹장 삭제 판단 · 직접" : "그룹장 삭제 판단 · 상위 판단",
                    source: "세션 그룹", tool: "answer_group_question", request: question.text, answer: answer)
                event.id = "groupDecision:" + item.id.uuidString + ":" + question.id
                event.guardDecision = question.deletionReview?.risk
                return contextualEvent(event)
            }
            _ = try await replyTerminalQuestion(current, object: ["questionID": question.terminalID, "revision": frame.revision, "choice": choice - 1],
                                                automaticAuthorization: { try verifyCurrentQuestion() }, authorizationSource: "세션 그룹",
                                                permission: question.isPermission, deletionAudit: deletionAudit)
            var state = try groupOrchestration()
            if state.current(groupID: groupID, workerMemberID: memberID)?.question?.id == question.id {
                state.clearQuestion(item.id)
                try saveGroupOrchestration(state)
                groupQuestionSeen[item.id] = nil
            }
            if deletionAudit == nil {
                log(AuditEvent(sessionID: worker.id, summary: "세션 그룹 작업 \(item.shortID)",
                               outcome: question.isPermission ? "그룹장 위임 승인" : "그룹 질문 답변",
                               source: "세션 그룹", tool: "answer_group_question", request: question.text, answer: answer))
            }
            return ["taskID": item.id.uuidString, "questionID": question.id, "answer": answer, "permission": question.isPermission,
                    "message": (question.isPermission ? "사용자가 위임한 권한 승인에서" : "작업자의 질문에서") +
                        " ‘\(answer)’를 선택했습니다. 작업 완료 보고는 로컬 수신함에 저장됩니다. mailbox.inbox 또는 get_group_messages로 읽고 ack_group_messages로 수신 확인하세요."]
        case "ask_user":
            guard webStatus.ready else { throw RemoteHTTPError(409, "Mac에서 AutoApprove 웹 접속을 켠 뒤 질문을 게시해주세요.") }
            var params = object
            if let id = params["sessionID"] as? String, sessions[id]?.phase == .ended || sessions[id] == nil { params.removeValue(forKey: "sessionID") }
            let request = try webQuestions.create(params, owner: owner)
            return ["request": try encoded(request), "urls": urls("request=" + request.id)]
        case "get_user_answers":
            guard let id = object["requestID"] as? String else { throw RemoteHTTPError(400, "질문 ID를 지정해주세요.") }
            return ["request": try encoded(webQuestions.get(id, owner: owner))]
        case "get_diagnostics": return await diagnostics()
        case "list_screens": return ["sources": try await encoded(testScreens.availableSources())]
        case "start_screen_share":
            guard webStatus.ready else { throw RemoteHTTPError(409, "Mac에서 AutoApprove 웹 접속을 켠 뒤 공유해주세요.") }
            let share = try await testScreens.start(object, owner: owner)
            return ["share": try encoded(share), "urls": urls("share=" + share.id), "message": "휴대폰의 테스트 화면에서 볼 수 있습니다. 시험을 마치면 공유를 종료해주세요."]
        case "stop_screen_share":
            guard let id = object["shareID"] as? String else { throw RemoteHTTPError(400, "공유 ID를 지정해주세요.") }
            try testScreens.stop(id, owner: owner); return ["stopped": true]
        case let name where name.hasPrefix("desktop_"):
            return try await backgroundDesktop.handle(tool: name, object, owner: owner)
        case "disconnect":
            mcpInitializations = mcpInitializations.filter { $0.value.owner != owner }
            groupMCPIdentities.removeValue(forKey: owner); backgroundDesktop.release(owner: owner)
            testScreens.stopAll(owner: owner); webQuestions.cancel(owner: owner); return ["ok": true]
        default: throw RemoteHTTPError(400, "지원하지 않는 MCP 도구입니다.")
        }
    }
}
