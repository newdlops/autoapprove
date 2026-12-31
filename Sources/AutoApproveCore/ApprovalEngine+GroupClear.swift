import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    func loadGroupClears() throws -> [SessionGroupClearOperation] {
        if let groupClearOperations { return groupClearOperations }
        let values: [SessionGroupClearOperation]
        if let saved = store.value("sessionGroupClearOperations") {
            guard let bytes = saved.data(using: .utf8), let decoded = try? JSONDecoder().decode([SessionGroupClearOperation].self, from: bytes), decoded.count <= 40 else { throw AppError.message("그룹 초기화 기록을 읽지 못했습니다. 기존 기록은 유지합니다.") }
            values = decoded
        } else { values = [] }
        groupClearOperations = values; return values
    }
    func saveGroupClears(_ values: [SessionGroupClearOperation]) throws {
        try store.set("sessionGroupClearOperations", String(decoding: JSONEncoder().encode(values), as: UTF8.self))
        groupClearOperations = values
        groupClearChanges.notify()
    }
    func groupClearActive(_ id: UUID) -> Bool { (try? loadGroupClears().contains { $0.groupID == id && !$0.done }) == true }
    func latestMemberClear(groupID: UUID, memberID: UUID) -> (job: SessionGroupClearOperation, target: SessionGroupClearTarget)? {
        for job in ((try? loadGroupClears()) ?? []).reversed() where job.groupID == groupID {
            if let target = job.targets.first(where: { $0.memberID == memberID }) { return (job, target) }
        }
        return nil
    }

    func clearForAssignment(groupID: UUID, member: SessionGroupMember) -> (id: UUID, target: SessionGroupClearTarget)? {
        if let entry = latestMemberClear(groupID: groupID, memberID: member.id),
           entry.target.agent == member.agent.rawValue, entry.target.cwd == member.cwd,
           member.providerHome == nil || entry.target.providerHome == member.providerHome,
           member.runtimeID == nil || member.runtimeID == entry.target.runtimeID,
           !entry.target.terminal || entry.target.phase == "needs_review" {
            return (entry.job.id, entry.target)
        }
        guard let runtime = member.runtimeID else { return nil }
        for job in ((try? loadGroupClears()) ?? []).reversed() where !job.done {
            if let target = job.targets.first(where: { !$0.terminal && $0.runtimeID == runtime && $0.agent == member.agent.rawValue && $0.providerHome == member.providerHome }) {
                return (job.id, target)
            }
        }
        return nil
    }

    func pendingClear(groupID: UUID, memberID: UUID, runtime: String? = nil) -> SessionGroupClearTarget? {
        for job in (try? loadGroupClears()) ?? [] where !job.done {
            if let target = job.targets.first(where: {
                !$0.terminal && ((job.groupID == groupID && $0.memberID == memberID) || (runtime != nil && $0.runtimeID == runtime))
            }) { return target }
        }
        return nil
    }

    func clearAllowsDelivery(_ message: SessionGroupMessage) throws -> Bool {
        guard let target = pendingClear(groupID: message.groupID, memberID: message.recipientID) else {
            let last = latestMemberClear(groupID: message.groupID, memberID: message.recipientID)?.target
            return last?.awaitingModelReview != true
        }
        guard target.phase == "waiting" else { return false }
        switch message.kind {
        case .report, .choiceQuestion:
            // A leader that clears itself last must still receive its workers' results and questions.
            return true
        case .reply, .waitNotice:
            return try groupOrchestration().current(groupID: message.groupID, workerMemberID: message.recipientID)?.status == .working
        default: return false
        }
    }

    /// Call before reserving a new assignment. A failure is still a barrier for the old conversation.
    func assignmentHold(groupID: UUID, member: SessionGroupMember, task: SessionGroupAssignment?,
                                replacing: Bool = false) -> RemoteHTTPError? {
        let detail = ["delivery": "not_started", "memberID": member.id.uuidString]
        if let (job, target) = latestMemberClear(groupID: groupID, memberID: member.id),
           !target.terminal || (target.phase != "completed" && target.savedID.caseInsensitiveCompare(member.conversationID) == .orderedSame) {
            let retry = target.terminal
            return RemoteHTTPError(409, retry ? "초기화가 완료되지 않았습니다. 결과를 확인하고 새 requestID로 초기화한 뒤 배정해주세요." : "현재 작업 보고와 세션 초기화가 끝날 때까지 다음 과제를 보류합니다.",
                diagnostics: detail.merging(["requestID": job.id.uuidString, "phase": target.phase,
                    "nextTool": retry ? "clear_group_member" : "get_group_clear_status"]) { _, new in new })
        }
        if pendingClear(groupID: groupID, memberID: member.id, runtime: member.runtimeID) != nil {
            return RemoteHTTPError(409, "이 터미널의 세션 초기화가 끝난 뒤 배정해주세요.", diagnostics: detail)
        }
        guard let task, task.isDelivered, task.workerConversationID?.caseInsensitiveCompare(member.conversationID) == .orderedSame else { return nil }
        if task.status == .working {
            guard !replacing else { return nil }
            return RemoteHTTPError(409, "현재 과제의 완료 보고를 기다려주세요. 진행 중인 과제를 명시적으로 교체하려면 replace_group_task를 사용하세요.",
                diagnostics: detail.merging(["taskID": task.id.uuidString, "nextTool": "get_group_status"]) { _, new in new })
        }
        return RemoteHTTPError(409, "앞 과제 보고의 인계 파일을 확인하고 구성원의 세션을 초기화한 뒤 다음 과제를 배정해주세요.",
            diagnostics: detail.merging(["taskID": task.id.uuidString, "nextTool": "clear_group_member"]) { _, new in new })
    }

    /// During /clear the verified terminal can move to its new ID before group membership is committed.
    /// The exact terminal may inspect the active receipt it belongs to while membership catches up.
    func transitioningClearMember(_ job: SessionGroupClearOperation?, group: SessionGroup, caller: SessionGroupLiveSession,
                                         attribution: String, object: JSONObject, observed: [SessionGroupLiveSession]) -> SessionGroupMember? {
        guard let job, job.groupID == group.id, caller.codexGroupDelegate == nil else { return nil }
        let runtime: String
        switch attribution {
        case "process": runtime = caller.id
        case "codex_mcp_metadata":
            guard let bound = object["codexCallerRuntimeID"] as? String,
                  let session = sessions[bound], let id = caller.conversationID.flatMap(UUID.init(uuidString:)),
                  groupMCPIdentity(for: session, home: caller.providerHome)?.conversationID == id else { return nil }
            runtime = bound
        default: return nil
        }
        guard let live = observed.first(where: { $0.id == runtime }), !live.providerIdentityAmbiguous,
              let target = job.targets.first(where: { $0.phase == "issued" && $0.runtimeID == runtime }),
              target.agent == live.session.agent.rawValue, target.pid == live.session.pid, target.started == live.session.started,
              target.tty == live.session.tty, target.cwd == live.session.cwd, target.providerHome == live.providerHome,
              let member = group.members.first(where: { $0.id == target.memberID }),
              member.agent == live.session.agent, member.runtimeID == runtime, member.providerHome == target.providerHome,
              [target.savedID, target.beforeID].contains(where: { UUID(uuidString: $0) == UUID(uuidString: member.conversationID) }) else { return nil }
        return member
    }

    func groupClearReceipt(_ job: SessionGroupClearOperation, request: UUID, seconds: Int,
                                   caller: SessionGroupMember) async throws -> JSONObject {
        var result = job.receipt(for: request)
        let selected = job.memberRequests?[request] ?? job.selectedMemberID
        let awaitsOwnInput = (selected == nil || selected == caller.id) && job.targets.contains { $0.memberID == caller.id && $0.phase == "waiting" }
        guard seconds > 0, !awaitsOwnInput, result["done"] as? Bool == false else { return result }
        let signal = groupClearChanges.observe()
        let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
        while result["done"] as? Bool == false, !remoteInputStopped {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            await signal.waitForChange(timeout: remaining)
            try Task.checkCancellation()
            guard let current = try loadGroupClears().first(where: { $0.id == job.id }) else {
                throw RemoteHTTPError(404, "초기화 요청을 찾지 못했습니다.")
            }
            result = current.receipt(for: request)
        }
        let group = try SessionGroupStore(directory: paths.directory).load().first { $0.id == job.groupID }
        let member = group?.members.first { $0.id == caller.id }
        let ownNewID = try loadGroupClears().first { $0.id == job.id }?.targets.first { $0.memberID == caller.id }?.afterID
        guard let member, member.agent == caller.agent, member.providerHome == caller.providerHome,
              member.runtimeID == caller.runtimeID, [caller.conversationID, ownNewID].compactMap({ $0 }).contains(where: {
                  $0.caseInsensitiveCompare(member.conversationID) == .orderedSame
              }) else { throw RemoteHTTPError(403, "초기화를 기다리는 동안 호출자의 그룹 연결이 바뀌었습니다.") }
        return result
    }

    private func codexSettingsID(home: String, thread: String) -> String {
        URL(fileURLWithPath: home).standardizedFileURL.path + ":" + thread.lowercased()
    }

    package func selectedCodexSettings(home: String, thread: String) -> TerminalProfileExecutionSettings {
        let id = codexSettingsID(home: home, thread: thread)
        if let value = store.value("codexSelectedSettings:" + id),
           let settings = try? JSONDecoder().decode(TerminalProfileExecutionSettings.self, from: Data(value.utf8)).validated(agent: "codex") {
            return settings
        }
        return .init(model: store.value("codexSelectedModel:" + id))
    }

    package func rememberCodexSettings(_ settings: TerminalProfileExecutionSettings, home: String, thread: String) throws {
        guard !settings.isEmpty else { return }
        let data = try JSONEncoder().encode(settings.validated(agent: "codex"))
        try store.set("codexSelectedSettings:" + codexSettingsID(home: home, thread: thread), String(decoding: data, as: UTF8.self))
    }

    /// Read the exact predecessor before /clear. An empty thread may not have
    /// a rollout yet, so keep its last acknowledged speed as a fallback.
    private func settingsBeforeClear(_ session: AgentSession, target: SessionGroupClearTarget) async throws -> TerminalProfileExecutionSettings {
        guard let home = target.providerHome else { return .init() }
        let selected = selectedCodexSettings(home: home, thread: target.beforeID)
        if target.phase == "waiting", usesLiveDiagnosticTargets, CodexQueueTransport.isAvailable(home: home) {
            let source = CodexReplyTarget(executable: "", home: home, threadID: target.beforeID.lowercased())
            let current = try await Task.detached(priority: .userInitiated) {
                let connection = try CodexSessionModelOptions.clearConnection(session, target: source)
                return try CodexSessionModelOptions.settingsForClear(source, cwd: session.cwd) {
                    try connection.request($0, $1, classifyError: true)
                }
            }.value
            return current.fillingMissing(from: selected)
        }
        // Manual leader clears and legacy receipts can arrive after the old
        // thread has been unloaded. Never resume the predecessor in this path.
        let live = SessionGroupLiveSession(session: session, conversationID: target.beforeID, providerHome: home)
        let reader = profileExecutionSettingsReader
        let observed = await Task.detached(priority: .utility) { reader(live) }.value
        let settings = selected.fillingMissing(from: observed ?? .init())
        if target.phase == "waiting", usesLiveDiagnosticTargets, !settings.isEmpty {
            throw AppError.message("선택한 설정을 복구할 Codex 서버가 연결되지 않아 초기화를 보류했습니다.")
        }
        return settings
    }

    func scheduleObservedLeaderModelClear(_ live: SessionGroupLiveSession, before: String, at: Date) throws -> Bool {
        guard live.session.agent == .codex, let home = live.providerHome, let next = live.conversationID,
              let group = try SessionGroupStore(directory: paths.directory).load().first(where: { group in
                  group.members.contains { group.isLeader($0.id) && $0.runtimeID == live.id && $0.cwd == live.session.cwd &&
                      $0.providerHome == home && UUID(uuidString: $0.conversationID) == UUID(uuidString: before) }
              }), let member = group.members.first(where: { group.isLeader($0.id) && $0.runtimeID == live.id }) else { return false }
        var operations = try loadGroupClears()
        if operations.contains(where: { !$0.done && $0.targets.contains { !$0.terminal && $0.identifies(live.session) } }) { return true }
        // Only an observed /clear on this leader owns this transition.
        // An ordinary resume or member replacement must keep its own model.
        try makeRoomForGroupClear(&operations)
        var target = SessionGroupClearTarget(member: member, live: live)
        target.phase = "issued"; target.issuedAt = at; target.afterID = next
        target.observedManualClear = true; target.processVerifiedBefore = false
        operations.append(.init(id: UUID(), groupID: group.id, callerMemberID: member.id, targets: [target], selectedMemberID: member.id))
        try saveGroupClears(operations)
        scheduleGroupClears()
        return true
    }

    func makeRoomForGroupClear(_ jobs: inout [SessionGroupClearOperation]) throws {
        let reserved = Set((try groupOrchestration().queue ?? []).compactMap(\.waitingForClear))
        jobs.removeAll { $0.done && !reserved.contains($0.id) && Date().timeIntervalSince($0.createdAt) > 604800 }
        if jobs.count >= 40 { jobs.removeAll { $0.done && !reserved.contains($0.id) } }
        guard jobs.count < 40 else { throw RemoteHTTPError(409, "진행 중인 그룹 초기화 요청이 너무 많습니다.") }
    }

    private func saveGroupClearTarget(_ request: UUID, _ target: SessionGroupClearTarget) throws {
        var values = try loadGroupClears()
        guard let ji = values.firstIndex(where: { $0.id == request }), let ti = values[ji].targets.firstIndex(where: { $0.memberID == target.memberID }) else { throw AppError.message("초기화 요청이 바뀌었습니다.") }
        if values[ji].targets[ti] == target { return }
        let saved = values[ji].targets[ti]
        // A manual ID refresh can finish a needs_review receipt. No worker
        // may take it back to waiting or overwrite a different confirmed ID.
        let verified = saved.phase == "needs_review" && (target.phase == "needs_review" || target.phase == "completed") &&
            target.afterID != nil && (saved.afterID == nil || saved.afterID == target.afterID)
        guard !Task.isCancelled, !saved.terminal || verified else { throw CancellationError() }
        values[ji].targets[ti] = target; try saveGroupClears(values)
    }

    /// A registry/rollout can appear after the initial probes. Reopen only
    /// verification of the last write on that exact terminal, never its input.
    func resumeDelayedGroupClears(_ groups: [SessionGroup], live: [SessionGroupLiveSession],
                                  sources: [SessionGroupLiveSession]) throws {
        var jobs = try loadGroupClears()
        var seen = Set<String>(), changed = false
        for ji in jobs.indices.reversed() {
            for ti in jobs[ji].targets.indices {
                var target = jobs[ji].targets[ti]
                guard seen.insert(target.runtimeID).inserted, target.phase == "needs_review",
                      target.afterID == nil, let issued = target.issuedAt,
                      let row = live.first(where: { $0.id == target.runtimeID }),
                      target.identifies(row.session), target.providerHome == row.providerHome,
                      !row.providerIdentityAmbiguous, let next = row.conversationID.flatMap(UUID.init(uuidString:)),
                      next != UUID(uuidString: target.beforeID), next != UUID(uuidString: target.savedID),
                      let group = groups.first(where: { $0.id == jobs[ji].groupID }),
                      let member = group.members.first(where: { $0.id == target.memberID }),
                      member.runtimeID == row.id, member.providerHome == nil || member.providerHome == row.providerHome,
                      [target.savedID, target.beforeID, next.uuidString].contains(where: { UUID(uuidString: $0) == UUID(uuidString: member.conversationID) }),
                      SessionGroupMatching.permitsIdentityRefresh(member, candidate: row, conversation: next, live: live),
                      !group.members.contains(where: { $0.id != member.id && $0.agent == member.agent &&
                          ($0.runtimeID == row.id || UUID(uuidString: $0.conversationID) == next) }) else { continue }
                // A cached status, directory, or saved group UUID is not a new observation.
                let source = sources.first { $0.id == row.id }
                let processChanged = source?.conversationID.flatMap(UUID.init(uuidString:)) == next &&
                    (row.session.agent != .codex || target.processVerifiedBefore != nil)
                let mcp = groupMCPIdentity(for: row.session, home: row.providerHome)
                guard processChanged || (row.session.agent == .codex && mcp?.conversationID == next &&
                    (mcp?.receivedAt ?? .distantPast) >= issued) else { continue }
                target.phase = "issued"
                target.verificationResumedAt = Date()
                target.identityAttempts = 0
                // Only Codex can need an asynchronous settings restore. Other
                // CLIs re-read the registry before committing on the next pass.
                if row.session.agent == .codex { target.afterID = next.uuidString.lowercased() }
                target.retryLeaderClearIfUnchanged = false
                target.detail = "새 세션 ID를 확인해 기존 초기화 요청을 마무리합니다."
                jobs[ji].targets[ti] = target
                changed = true
            }
        }
        if changed {
            try saveGroupClears(jobs)
            scheduleGroupClears()
        }
    }

    func scheduleGroupClears() {
        // An empty inventory on startup does not establish that the original
        // processes exited. Resume only after a successful discovery snapshot.
        guard groupClearDiscoveryReady, groupClearTask == nil, !remoteInputStopped else { return }
        groupClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            var attempts: [String: TimeInterval] = [:]
            while !Task.isCancelled, let self, !self.remoteInputStopped {
                guard let jobs = try? self.loadGroupClears(), jobs.contains(where: { !$0.done }) else { self.groupClearTask = nil; return }
                if !self.snapshot.paused {
                    var seen = Set<String>()
                    let waiting = jobs.filter { !$0.done }.flatMap { job in
                        job.targets.filter { !$0.terminal && seen.insert($0.runtimeID).inserted }.map { (job, $0) }
                    }.sorted { attempts[$0.1.runtimeID, default: 0] < attempts[$1.1.runtimeID, default: 0] }
                    for (job, target) in waiting {
                        guard !Task.isCancelled, !self.remoteInputStopped else { return }
                        let id = target.runtimeID
                        guard self.groupClearWorkers[id] == nil, self.groupClearWorkers.count < 4 else { continue }
                        let now = ProcessInfo.processInfo.systemUptime
                        if let previous = attempts[id], now - previous < self.groupClearInterval { continue }
                        attempts[id] = now
                        self.groupClearWorkers[id] = Task { @MainActor [weak self] in
                            guard let self, !Task.isCancelled else { return }
                            defer {
                                if !Task.isCancelled {
                                    attempts[id] = ProcessInfo.processInfo.systemUptime
                                    self.groupClearWorkers.removeValue(forKey: id)
                                }
                            }
                            guard !self.remoteInputStopped, !self.snapshot.paused,
                                  self.groupClearOperations?.first(where: { $0.id == job.id })?.targets.contains(target) == true else { return }
                            await self.advanceGroupClear(job, target: target)
                        }
                    }
                }
                // Saving an attempt wakes receipt readers. It must not also consume
                // the next attempt before the CLI has published its new identity.
                guard self.groupClearOperations?.contains(where: { !$0.done }) == true else {
                    self.groupClearTask = nil
                    return
                }
                let observation = self.groupClearChanges.observe(initiallyPending: false)
                await observation.waitForChange(timeout: self.groupClearInterval)
            }
        }
    }
    private func clearFrameReady(_ raw: String, agent: AgentKind) -> Bool {
        if agent == .codex, CodexStatusIdentity.modalPage(raw) != nil { return false }
        guard !RemoteMessageReadiness.hasMenu(raw, agent: agent), ActivityDetector.detect(raw, agent: agent).phase != .working else { return false }
        return agent == .codex ? CodexGoalScreen.ready(raw) : agent == .agy ? AgyComposerReadiness.isEmpty(raw) : ClaudeComposerReadiness.isEmpty(raw)
    }
    // After a confirmed /status, keep the original query and its stream alive
    // across Terminal outages. Returning to the clear loop here would turn our
    // own modal into an unrelated, already-open window on the next pass.
    static func groupFrameReadDelay(retry: Int, elapsed: TimeInterval, restoringStatus: Bool,
                                    cooldown: TimeInterval) -> TimeInterval? {
        if !restoringStatus { return retry < 4 ? Double(200 << retry) / 1000 : nil }
        let remaining = 600 - elapsed
        guard remaining > 0 else { return nil }
        let backoff = Double(200 << min(retry, 6)) / 1000
        return min(remaining, max(backoff, min(15, cooldown)))
    }

    func readGroupTerminalFrame(_ original: AgentSession, restoringStatus: Bool = false) async throws -> RemoteTerminalFrame {
        var retry = 0
        let started = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            guard !remoteInputStopped, !snapshot.paused, let current = sessions[original.id],
                  current.pid == original.pid, current.started == original.started, current.tty == original.tty,
                  current.terminal == original.terminal, current.cwd == original.cwd, current.agent == original.agent,
                  current.phase != .ended else { throw AppError.message("원래 터미널의 연결이나 입력 상태가 바뀌었습니다.") }
            do {
                return try await remoteTerminal(sessionID: current.id, realtime: true, textOnly: true, requireFresh: true)
            } catch {
                let reason = (error as? AutomationIPC.ReadNotStarted)?.reason ?? (error as? AutomationIPC.Failure)
                guard reason == .busy || reason == .open || reason == .timeout || (error as? RemoteHTTPError)?.status == 503 ||
                      TerminalAppleEvents.isTransientReadFailure(error) else { throw error }
                let restoring = restoringStatus && original.agent == .codex && original.terminal == .terminal &&
                    groupStatusQueries.contains(original.id) && sendingMessages.contains(original.id)
                guard let delay = Self.groupFrameReadDelay(retry: retry, elapsed: ProcessInfo.processInfo.systemUptime - started,
                    restoringStatus: restoring, cooldown: restoring ? AutomationIPC.shared.cooldownRemaining(ScreenHost.terminal.title) : 0)
                else { throw Self.beforeTerminalWrite(error) }
                try await Task.sleep(for: .seconds(delay))
                retry += 1
            }
        }
    }

    private struct ClearModelPending: Error, LocalizedError {
        var errorDescription: String? { "새 대화의 모델 복구를 기다리고 있습니다." }
    }

    private func advanceGroupClear(_ job: SessionGroupClearOperation, target initial: SessionGroupClearTarget) async {
        var target = initial
        do {
            if target.memberID == job.callerMemberID, let current = try loadGroupClears().first(where: { $0.id == job.id }),
               current.targets.contains(where: { $0.memberID != job.callerMemberID && !$0.terminal }) { return }
            guard let current = sessions[target.runtimeID], target.identifies(current), current.phase != .ended else {
                target.phase = target.issuedAt == nil ? "failed" : "needs_review"
                target.detail = target.issuedAt == nil ? "원래 터미널이 종료되거나 교체되어 초기화하지 않았습니다." :
                    "전달 후 원래 터미널을 확인할 수 없습니다. 초기화를 다시 보내지 않습니다."
                try saveGroupClearTarget(job.id, target); return
            }
            if let issued = target.issuedAt, target.phase == "issued", target.afterID == nil,
               target.retryLeaderClearIfUnchanged != true, Date().timeIntervalSince(target.verificationResumedAt ?? issued) >= 90 {
                target.phase = "needs_review"
                target.detail = "전달 후 90초 동안 새 대화를 확인하지 못했습니다. 재전송 없이 새 ID를 기다립니다."
                try saveGroupClearTarget(job.id, target); return
            }
            guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == job.groupID }),
                  let member = group.members.first(where: { $0.id == target.memberID }), member.agent == current.agent,
                  target.phase != "waiting" || group.leaderMemberID == nil || group.canManage(job.callerMemberID, member: target.memberID),
                  member.runtimeID == nil || member.runtimeID == current.id, member.providerHome == nil || target.providerHome == nil || member.providerHome == target.providerHome else {
                target.phase = target.dispatched ? "needs_review" : "failed"; target.detail = "그룹 소속이나 원래 연결이 바뀌었습니다."; try saveGroupClearTarget(job.id, target); return
            }
            func readyFrame() async throws -> RemoteTerminalFrame? {
                guard !(await userInputHasPriority(current.id,backgroundOnly:true)), !snapshot.paused, !automaticInputBusy(current.id),
                      sessions[current.id]?.pendingInTerminal == false, sessions[current.id]?.phase != .approval,
                      !sendingMessages.contains(current.id), !groupStatusQueries.contains(current.id) else { return nil }
                let frame = try await readGroupTerminalFrame(current)
                if current.agent == .codex, CodexStatusIdentity.modalPage(frame.screen) != nil {
                    throw AppError.message("원래 Terminal 탭에 상태 창이 열려 있습니다. 상태 창을 닫고 초기화 결과를 확인해주세요.")
                }
                guard clearFrameReady(frame.screen, agent: current.agent) else { return nil }
                return frame
            }
            func codexProcessID() async throws -> String? {
                // A PID-only read omits the parent shell. The directory proof
                // needs both records to verify the original Terminal tab UUID.
                guard current.agent == .codex,
                      let live = try await readSessionGroupSessions(selectedIDs: [current.id], reconcile: false, useStatusCache: false).first,
                      target.identifies(live.session),
                      live.providerHome == target.providerHome, !live.providerIdentityAmbiguous, live.codexIdentityFromMCP != true,
                      let id = live.conversationID, let uuid = UUID(uuidString: id),
                      groupStatusIdentities[current.id]?.contradictedRollout != uuid else { return nil }
                return id
            }
            let leaderSelfClear = target.memberID == job.callerMemberID && group.isLeader(target.memberID)
            if current.agent == .codex, target.phase == "issued", let confirmed = target.afterID {
                if let retry = target.retryModelAt, retry > Date() { return }
                // A verified replacement thread is sufficient to retry its scoped settings RPC.
                if let since = target.issuedAt, let bound = groupMCPIdentity(for: current, home: target.providerHome),
                   bound.receivedAt >= since, let id = bound.conversationID,
                   id != UUID(uuidString: target.beforeID), id != UUID(uuidString: confirmed) {
                    throw AppError.message("모델 복구 중 터미널의 대화가 다시 바뀌었습니다.")
                }
                try await finishGroupClear(job, target: target, current: current, newID: confirmed)
                return
            }
            if leaderSelfClear, current.agent == .codex, target.phase == "issued", target.afterID == nil, target.retryLeaderClearIfUnchanged == true {
                guard try await readyFrame() != nil else { return }
                let thread = try await statusConversationID(current, backgroundOnly: true, markRepeatedCard: true, forGroupClear: true)
                guard UUID(uuidString: thread) == UUID(uuidString: target.beforeID) else {
                    try await finishGroupClear(job, target: target, current: current, newID: thread)
                    return
                }
                target.phase = "waiting"
                target.retryLeaderClearIfUnchanged = false
                target.issuedAt = nil
                target.verifiedAt = Date()
                target.identityAttempts = 0
                try saveGroupClearTarget(job.id, target)
            }
            if target.phase == "waiting" {
                guard !groupWorkerActions.contains(current.id) else { return }
                if try groupOrchestration().assignments.contains(where: {
                    $0.workerSessionID == current.id && $0.status == .working &&
                    ($0.workerConversationID == nil || $0.workerConversationID?.caseInsensitiveCompare(target.savedID) == .orderedSame)
                }) {
                    target.detail = "현재 과제의 완료 보고를 기다립니다. 다음 과제는 초기화 후 전달합니다."
                    try saveGroupClearTarget(job.id, target)
                    return
                }
                guard let frame = try await readyFrame() else { return }
                if target.verifiedAt.map({ Date().timeIntervalSince($0) > 10 }) ?? true {
                    let id: String
                    let processID = try await codexProcessID()
                    // false records an empty pre-clear rollout lookup. nil is a legacy or conflicting baseline.
                    target.processVerifiedBefore = current.agent == .codex && processID == nil ? false : nil
                    if let fresh = processID, UUID(uuidString: fresh) == UUID(uuidString: target.savedID) {
                        id = fresh
                        target.processVerifiedBefore = true
                    } else if current.agent == .codex, processID == nil, let bound = groupMCPIdentity(for: current, home: target.providerHome),
                              bound.home == target.providerHome, let thread = bound.conversationID,
                              thread == UUID(uuidString: target.savedID) {
                        id = thread.uuidString.lowercased()
                    } else if current.agent == .codex, processID == nil, let named = await groupNamedConversation(current, checkResumeTitle: true),
                              named.home == target.providerHome, UUID(uuidString: named.id) == UUID(uuidString: target.savedID) {
                        id = named.id
                    } else if current.agent == .claude || current.agent == .agy, let live = try await readSessionGroupSessions(runtimeID: current.id, reconcile: false, useStatusCache: false).first, !live.providerIdentityAmbiguous, let fresh = live.conversationID { id = fresh }
                    else { id = try await statusConversationID(current, backgroundOnly: true, markRepeatedCard: true, forGroupClear: true) }
                    target.beforeID = id; target.verifiedAt = Date(); target.identityAttempts = 0; try saveGroupClearTarget(job.id, target)
                    if current.agent == .codex { try await waitForGroupStatusInput(current,backgroundOnly:true) }
                }
                if current.agent == .codex {
                    target.retainedSettings = try await settingsBeforeClear(current, target: target)
                    try Task.checkCancellation()
                    guard sessions[current.id].map(target.identifies) == true else { return }
                }
                let issued = Date()
                target.phase = "issued"; target.issuedAt = issued
                target.detail = "초기화 전달 후 새 세션 ID를 확인합니다."
                try saveGroupClearTarget(job.id, target)
                do {
                    _ = try await sendOriginalTerminalMessage(current, object: ["text": current.agent == .agy ? "/new" : "/clear", "revision": frame.revision], textOnly: true, backgroundOnly: true, callerConfirmsCommand: !(leaderSelfClear && current.agent == .codex), preflight: { _ in
                        let latest = try await self.remoteTerminal(sessionID: current.id, realtime: true, textOnly: true, requireFresh: true)
                        let userPriority=await self.userInputHasPriority(current.id,backgroundOnly:true)
                        let latestGroup = try SessionGroupStore(directory: self.paths.directory).load().first { $0.id == job.groupID }
                        guard self.sessions[current.id]?.cwd == target.cwd, let latestGroup, latestGroup.leaderMemberID == nil || latestGroup.canManage(job.callerMemberID, member: target.memberID),
                              let latestMember = latestGroup.members.first(where: { $0.id == target.memberID }),
                              latestMember.runtimeID == nil || latestMember.runtimeID == current.id,
                              latestMember.agent == current.agent,
                              [target.savedID, target.beforeID].contains(where: { UUID(uuidString: $0) == UUID(uuidString: latestMember.conversationID) }) else {
                            throw RemoteHTTPError(409, "그룹 소속이나 초기화 권한이 바뀌어 입력하지 않았습니다.", diagnostics: ["delivery": "not_started"])
                        }
                        let reason = self.snapshot.paused ? "AutoApprove가 일시정지되었습니다." :
                            userPriority ? "대상 세션의 사용자 입력 우선권을 기다립니다." :
                            self.automaticInputBusy(current.id) ? "대상 세션의 자동 입력 완료를 기다립니다." :
                            !self.clearFrameReady(latest.screen,agent:current.agent) ? "대상 화면에서 빈 입력창을 확인하지 못했습니다." : nil
                        if let reason {throw RemoteHTTPError(409,reason,diagnostics:["delivery":"not_started"])}
                    })
                } catch {
                    if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" {
                        target.phase = "waiting"; target.issuedAt = nil; target.verifiedAt = nil
                    }
                    target.detail = error.localizedDescription
                    try saveGroupClearTarget(job.id, target)
                }
                guard target.phase == "issued" else { return }
                if current.agent == .codex, codexDirectories[current.id]?.id == UUID(uuidString: target.beforeID) {
                    retireCodexDirectory(current.id)
                }
                groupStatusIdentities.removeValue(forKey: current.id)
                codexConnectionIndicators.removeValue(forKey: current.id)
                groupConnectionObservation = nil
                if current.agent == .codex { transitionCodexConversation(current.id, to: nil, at: issued) }
                else { groupConversationStarts[current.id] = (nil, issued) }
                // A call from the new thread may already have arrived during the terminal write.
                groupMCPIdentities = groupMCPIdentities.filter {
                    $0.value.runtimeID != current.id || $0.value.receivedAt >= issued
                }
            }
            guard !Task.isCancelled, !remoteInputStopped else { return }
            let newID: String?
            if current.agent == .claude || current.agent == .agy {
                let row = try await readSessionGroupSessions(runtimeID: current.id, reconcile: false, useStatusCache: false).first
                newID = row?.providerIdentityAmbiguous == false && row?.providerHome == target.providerHome ? row?.conversationID : nil
            }
            else if let since = target.issuedAt, let bound = groupMCPIdentity(for: current, home: target.providerHome),
                    bound.home == target.providerHome, bound.receivedAt >= since,
                    let thread = bound.conversationID, thread != UUID(uuidString: target.beforeID) {
                newID = thread.uuidString.lowercased()
            }
            else if target.processVerifiedBefore != nil, let fresh = try await codexProcessID(),
                    UUID(uuidString: fresh) != UUID(uuidString: target.beforeID) { newID = fresh }
            else {
                guard try await readyFrame() != nil else { return }
                newID = try await statusConversationID(current, backgroundOnly: true, markRepeatedCard: true, forGroupClear: true)
            }
            guard let newID, UUID(uuidString: newID) != nil, UUID(uuidString: newID) != UUID(uuidString: target.beforeID) else {
                target.identityAttempts += 1
                if target.identityAttempts >= 3 { target.phase = "needs_review"; target.detail = "새 ID를 확인하지 못했습니다. /clear는 다시 보내지 않습니다. 원래 터미널에서 세션 ID를 갱신해주세요." }
                try saveGroupClearTarget(job.id, target); return
            }
            guard !Task.isCancelled, !remoteInputStopped, let latest = sessions[current.id],
                  latest.phase != .ended, target.identifies(latest) else { return }
            try await finishGroupClear(job, target: target, current: latest, newID: newID)
        } catch is ClearModelPending { return } catch {
            guard !Task.isCancelled, !remoteInputStopped else { return }
            if let failure = error as? RemoteHTTPError, failure.diagnostics?["delivery"] == "not_started",
               failure.diagnostics?["reason"] == "terminal_focus" || failure.diagnostics?["retryable"] == "true" {
                // A read-only /status probe could not start. Keep the original clear phase, including after an issued write.
                target.detail = failure.localizedDescription
                try? saveGroupClearTarget(job.id, target)
                return
            }
            target.identityAttempts += 1
            if target.identityAttempts >= 3 { target.phase = target.phase == "issued" ? "needs_review" : "failed" }
            target.detail = error.localizedDescription; try? saveGroupClearTarget(job.id, target)
        }
    }
    func finishGroupClear(_ job: SessionGroupClearOperation, target original: SessionGroupClearTarget, current: AgentSession, newID: String,
                          commitMembership: (() throws -> Void)? = nil) async throws {
        var target = original
        var restoredSettings: TerminalProfileExecutionSettings?
        guard let next = UUID(uuidString: newID), next != UUID(uuidString: target.beforeID),
              target.afterID.flatMap(UUID.init(uuidString:)).map({ $0 == next }) ?? true else {
            throw AppError.message("모델 복구 중 초기화한 대화가 바뀌었습니다.")
        }
        if current.agent == .codex, let home = target.providerHome {
            if target.retainedSettings.isEmpty {
                target.retainedSettings = try await settingsBeforeClear(current, target: target)
            }
            let selected = selectedCodexSettings(home: home, thread: newID)
            let settings = selected.fillingMissing(from: target.retainedSettings)
            if !settings.isEmpty {
                guard sessions[current.id].map(target.identifies) == true,
                      latestMemberClear(groupID: job.groupID, memberID: target.memberID)?.job.id == job.id else { throw ClearModelPending() }
                target.retainedSettings = settings
                if target.afterID == nil { target.identityAttempts = 0 }
                target.afterID = newID
                target.retryLeaderClearIfUnchanged = false
                try saveGroupClearTarget(job.id, target)
                do {
                    try await applyClearedCodexSettings(current, .init(executable: "", home: home, threadID: newID), settings)
                    try Task.checkCancellation()
                    guard latestMemberClear(groupID: job.groupID, memberID: target.memberID)?.job.id == job.id else { throw ClearModelPending() }
                    guard sessions[current.id].map(target.identifies) == true,
                          selectedCodexSettings(home: home, thread: newID) == selected else {
                        throw AppError.message("설정을 확인하는 동안 세션이나 선택이 바뀌었습니다.")
                    }
                    try rememberCodexSettings(settings, home: home, thread: newID)
                    restoredSettings = settings
                } catch is ClearModelPending { throw ClearModelPending() } catch {
                    guard !Task.isCancelled, latestMemberClear(groupID: job.groupID, memberID: target.memberID)?.job.id == job.id else { throw ClearModelPending() }
                    // The clear already succeeded. Retry settings only, even after restart.
                    target.identityAttempts += 1
                    target.retryModelAt = Date().addingTimeInterval(Double(target.identityAttempts * 2))
                    target.phase = target.identityAttempts >= 3 ? "needs_review" : "issued"
                    target.detail = "초기화된 대화의 모델·추론 수준·처리 속도 복구 대기 · " + error.localizedDescription
                    try saveGroupClearTarget(job.id, target)
                    throw ClearModelPending()
                }
            }
        }
        guard !Task.isCancelled, !remoteInputStopped, let latest = sessions[current.id], latest.phase != .ended,
              target.identifies(latest), latest.terminal == current.terminal,
              latestMemberClear(groupID: job.groupID, memberID: target.memberID)?.job.id == job.id else {
            throw ClearModelPending()
        }
        try commitMembership?()
        let groupStore = SessionGroupStore(directory: paths.directory), saved = try groupStore.load()
        guard let latestMember = saved.first(where: { $0.id == job.groupID })?.members.first(where: { $0.id == target.memberID }),
              latestMember.agent == current.agent, latestMember.providerHome == nil || latestMember.providerHome == target.providerHome,
              latestMember.runtimeID == nil || latestMember.runtimeID == target.runtimeID,
              [target.savedID, target.beforeID, newID].contains(where: { UUID(uuidString: $0) == UUID(uuidString: latestMember.conversationID) }) else { throw AppError.message("ID 확인 중 그룹 연결이 바뀌어 덮어쓰지 않았습니다.") }
        var updated = saved
        for gi in updated.indices {
            for mi in updated[gi].members.indices {
                let value = updated[gi].members[mi]
                guard value.agent == current.agent, value.runtimeID == target.runtimeID || (value.id == target.memberID && updated[gi].id == job.groupID),
                      value.providerHome == nil || value.providerHome == target.providerHome,
                      (value.id == target.memberID && updated[gi].id == job.groupID) ||
                        [target.beforeID, target.savedID].contains(where: { UUID(uuidString: $0) == UUID(uuidString: value.conversationID) }) else { continue }
                updated[gi].members[mi].conversationID = newID
                updated[gi].members[mi].runtimeID = target.runtimeID
                updated[gi].members[mi].providerHome = target.providerHome
                if let directory = codexDirectories[current.id], directory.id == next, !directory.retired,
                   directory.home == target.providerHome {
                    updated[gi].members[mi].cwd = directory.cwd
                } else if current.agent != .codex {
                    updated[gi].members[mi].cwd = latest.cwd
                }
            }
        }
        if updated != saved { try groupStore.save(updated, expected: saved) }
        target.afterID = newID
        guard let member = updated.first(where: { $0.id == job.groupID })?.members.first(where: { $0.id == target.memberID }),
              let live = recordClearedConversation(target, member: member, at: Date()) else {
            throw AppError.message("초기화 결과를 저장하는 동안 원래 터미널 연결이 바뀌었습니다.")
        }
        var state = try groupOrchestration()
        for group in updated {
            for member in group.members where member.runtimeID == current.id && member.agent == current.agent &&
                member.providerHome == target.providerHome && UUID(uuidString: member.conversationID) == next {
                state.rebindQueuedAfterClear(groupID: group.id, memberID: member.id, runtime: current.id,
                                             previous: target.beforeID, current: newID, savedID: target.savedID, request: job.id)
            }
        }
        try saveGroupOrchestration(state)
        if target.observedManualClear != true, target.memberID == job.callerMemberID, updated.first(where: { $0.id == job.groupID })?.isLeader(target.memberID) == true,
           let handoff = target.leaderHandoffPrompt() {
            _ = try groupMailbox().enqueue(groupID: job.groupID, senderID: target.memberID, recipientID: target.memberID,
                kind: .notice, text: handoff, sourceKey: "leaderHandoff:" + newID.lowercased(), priority: .urgent)
        }
        target.retryModelAt = nil
        target.phase = "completed"; target.detail = "초기화와 새 세션 ID 갱신을 확인했습니다."
        try saveGroupClearTarget(job.id, target)
        autosaveClearedConversation(live, previous: [target.beforeID, target.savedID], groupID: job.groupID,
                                    memberID: target.memberID, restoredSettings: restoredSettings)
        lastQueueScan = .distantPast
        publish(); refreshSessionGroupBadges(); scheduleGroupMailboxDelivery(); scheduleGroupDelivery()
    }

    func groupModelSettings(_ groups: [SessionGroup], observed: [SessionGroupLiveSession]) async -> [String: SessionGroupModelSettings] {
        let targets = groups.flatMap(\.members).compactMap { SessionGroupMatching.match($0, in: observed) }
        var values = await sessionModelSettings(targets)
        for live in targets where live.session.agent == .agy || live.session.agent == .claude {
            guard let screen = recentScreenModel(live.id), !live.providerIdentityAmbiguous,
                  let conversation = live.conversationID?.lowercased(),
                  sessions[live.id]?.providerID?.lowercased() == conversation else { continue }
            values[live.id] = values[live.id]?.mergingDisplay(screen) ?? screen
        }
        return values
    }

    /// Resolve only the display snapshot. A title observed by a window is not
    /// a group binding, a saved profile or permission to send input.
    public func modelDisplaySessions(_ supplied: [SessionGroupLiveSession]? = nil) async throws -> [SessionGroupLiveSession] {
        var result: [SessionGroupLiveSession]
        if let supplied { result = supplied }
        else { result = try await observedModelSessions() }
        let epoch = observationEpoch
        let started = Date()
        let byTTY = Dictionary(grouping: sessions.values.filter { $0.phase != .ended && $0.agent != .shell }, by: \.tty)
        let recordsByPID = ProcessDiscovery.index(records)
        let arguments = processArgumentsReader
        let verify = remoteProcessVerifier
        for host in [ScreenHost.terminal, .iterm] {
            guard let adapter = screenAdapters[host] else { continue }
            let candidates = result.filter { live in
                let session = live.session
                return session.agent == .codex && session.terminal == host.kind && live.conversationID == nil &&
                    !live.providerIdentityAmbiguous && live.providerHome != nil && byTTY[session.tty]?.count == 1 &&
                    recordsByPID[session.pid]?.key == session.id && remoteCanRead(session)
            }
            guard !candidates.isEmpty else { continue }
            let targets = candidates.map { live in
                ScreenTarget(tty: live.session.tty, handle: live.session.screenHandle,
                             sourcePID: live.session.pid, sourceStarted: live.session.started)
            }
            // Two host reads per refresh, even for a window with many background tabs.
            func frames() async -> [String: TerminalScreen] {
                guard let snapshot = try? await adapter.isolatedRead(host, {
                    try (adapter.identityScreens ?? adapter.screens)(targets)
                }), !snapshot.failures.contains(where: { $0.tty == nil }) else { return [:] }
                let failed = Set(snapshot.failures.compactMap(\.tty))
                return Dictionary(grouping: snapshot.screens, by: \.tty).compactMapValues {
                    $0.count == 1 && !failed.contains($0[0].tty) ? $0[0] : nil
                }
            }
            let first = await frames()
            try Task.checkCancellation()
            let matches = await Task.detached(priority: .utility) {
                let connections = CodexThreadSettingsConnection(timeout: 3)
                var loaded: [String: [String]] = [:]
                var matches: [String: (id: String, name: String)] = [:]
                for live in candidates {
                    let session = live.session, cwd = session.cwd
                    guard let frame = first[session.tty], let home = live.providerHome,
                          let title = CodexGroupNamedConversation.title(in: frame, cwd: cwd),
                          let name = CodexProfileConversationBinding.terminalName(title, cwd: cwd),
                          let record = recordsByPID[session.pid], (try? verify(session)) == true,
                          CodexServerLocation.connectedHome(pid: session.pid, hints: [home]) == home,
                          let server = connections.server(home: home), let peer = try? server.peerProcessID(),
                          CodexServerLocation.connectedHome(pid: session.pid, hints: [home], peerPID: peer) == home else { continue }
                    let resumed = arguments(record).flatMap(SessionRestartCommand.codexResumeID(arguments:))
                    guard let id = CodexGroupNamedConversation.lookup(title: title, cwd: cwd, home: home, resumed: resumed, loadedIDs: {
                        if let ids = loaded[home] { return ids }
                        let ids = try CodexSubagentApprovals.loadedThreadIDs(server)
                        loaded[home] = ids
                        return ids
                    }), CodexGroupNamedConversation.compatible(frame, id: id),
                    let row = connections.read(home: home, id: id), row["id"] as? String == id,
                    CodexQueueTransport.isLoadedRoot(row, cwd: cwd) else { continue }
                    matches[live.id] = (id, name)
                }
                return matches
            }.value
            guard !matches.isEmpty else { continue }
            let last = await frames()
            try Task.checkCancellation()
            guard epoch == observationEpoch, !remoteInputStopped else { throw CancellationError() }
            let issued = (groupClearOperations ?? []).flatMap(\.targets).filter { $0.phase == "issued" }
            for i in result.indices {
                let session = result[i].session
                guard let match = matches[session.id], let uuid = UUID(uuidString: match.id),
                      let current = sessions[session.id], remoteCanRead(current), current.tty == session.tty,
                      current.pid == session.pid, current.started == session.started, current.agent == .codex,
                      current.codexApprovalBinding.map({ UUID(uuidString: $0.threadID) == uuid }) ?? true,
                      current.cwd == session.cwd, current.terminal == host.kind, current.screenHandle == session.screenHandle,
                      (groupConversationStarts[session.id]?.since ?? .distantPast) <= started,
                      invalidatedGroupConversationIDs[session.id]?.contains(uuid) != true,
                      !issued.contains(where: {
                          $0.identifies(current) && $0.providerHome == result[i].providerHome && UUID(uuidString: $0.beforeID) == uuid
                      }),
                      let frame = last[session.tty], CodexGroupNamedConversation.compatible(frame, id: match.id),
                      let title = CodexGroupNamedConversation.title(in: frame, cwd: session.cwd),
                      CodexProfileConversationBinding.terminalName(title, cwd: session.cwd) == match.name else { continue }
                result[i].conversationID = match.id
            }
        }
        return result
    }

    private func observedModelSessions() async throws -> [SessionGroupLiveSession] {
        let current = sessions.values.filter { $0.agent != .shell && $0.phase != .ended && $0.pid > 0 && !isBackgroundGroupSession($0) }
        func matches(_ observed: [SessionGroupLiveSession]) -> Bool {
            guard observed.count == current.count else { return false }
            let byID = Dictionary(uniqueKeysWithValues: observed.map { ($0.id, $0.session) })
            return current.allSatisfy { session in
                guard let prior = byID[session.id] else { return false }
                return prior.cwd == session.cwd && prior.tty == session.tty && prior.providerID == session.providerID &&
                    prior.codexApprovalBinding?.threadID == session.codexApprovalBinding?.threadID
            }
        }
        if let cached = groupConnectionObservation, Date().timeIntervalSince(cached.at) < 5, matches(cached.sessions) { return cached.sessions }
        if let pending = groupIdentityObservationTask, let observed = try? await pending.value, matches(observed) { return observed }
        return try await readSessionGroupSessions(reconcile: false)
    }

    public func sessionModelSettings(_ targets: [SessionGroupLiveSession]) async -> [String: SessionGroupModelSettings] {
        let reader = groupModelSettingsReader
        var settings = await Task.detached(priority: .utility) { reader(targets) }.value
        for live in targets where live.session.agent == .agy {
            if let event = agyEvents[live.id], event.conversationId == live.conversationID?.lowercased(), let name = event.modelName {
                if let recorded = settings[live.id], recorded.model == name ||
                    (recorded.recordedAt ?? .distantPast) >= (event.modelRecordedAt ?? .distantPast) { continue }
                let model = TerminalModelDisplay.agyID(name) ?? String(name.prefix(160)).components(separatedBy: .controlCharacters).joined()
                var setting = SessionGroupModelSettings(model: nil, reasoningEffort: SessionGroupModelSettingsReader.agyEffort(model), source: "agy_hook", recordedAt: event.modelRecordedAt)
                setting.model = model
                settings[live.id] = setting
            }
        }
        // The last provider turn (and resume argv) can predate a successful
        // local command. A later turn becomes authoritative again.
        for live in targets where !live.providerIdentityAmbiguous {
            guard let applied = appliedModels[live.id], let date = applied.value.recordedAt,
                  let host = ScreenHost(kind: live.session.terminal),
                  applied.generation == remoteGeneration(live.session, host: host),
                  applied.conversation == (live.conversationID ?? live.session.providerID),
                  (groupConversationStarts[live.id]?.since ?? .distantPast) <= date,
                  (settings[live.id]?.recordedAt ?? .distantPast) < date else { continue }
            settings[live.id] = applied.value
        }
        return settings
    }

    public func recentScreenModel(_ id: String) -> SessionGroupModelSettings? {
        guard let session = sessions[id], session.phase != .ended, let host = ScreenHost(kind: session.terminal),
              let entry = observedModels[id], let at = entry.value.recordedAt, Date().timeIntervalSince(at) < 30,
              entry.generation == remoteGeneration(session, host: host),
              entry.conversation == (session.providerID ?? session.codexApprovalBinding?.threadID),
              (groupConversationStarts[id]?.since ?? .distantPast) <= at else { return nil }
        return entry.value
    }

    func recordScreenModel(_ raw: String, session: AgentSession, host: ScreenHost, at date: Date, identicalTo: Date? = nil) {
        let id = session.id
        guard session.agent != .shell else { return }
        let generation = remoteGeneration(session, host: host)
        let conversation = session.providerID ?? session.codexApprovalBinding?.threadID
        let prior = observedModels[id]
        guard (prior?.value.recordedAt ?? .distantPast) <= date else { return }
        var value: SessionGroupModelSettings
        if let identicalTo, let prior, prior.generation == generation, prior.conversation == conversation {
            guard prior.value.recordedAt == identicalTo else { return }
            value = prior.value
        } else if let parsed = SessionGroupModelSettings.terminalDisplay(raw, agent: session.agent, at: date) {
            value = parsed
        } else { return }
        let changed = prior?.generation != generation || prior?.conversation != conversation ||
            prior?.value.model != value.model || prior?.value.reasoningEffort != value.reasoningEffort ||
            prior?.value.serviceTier != value.serviceTier || date.timeIntervalSince(prior?.value.recordedAt ?? .distantPast) >= 30
        value.recordedAt = date
        observedModels[id] = ObservedModel(value: value, generation: generation, conversation: conversation)
        if changed { screenModelChanges.send() }
    }

    public func displayModelSettings(_ targets: [SessionGroupLiveSession]) async -> [String: SessionGroupModelSettings] {
        var values = await sessionModelSettings(targets)
        let active = sessions.values.filter { $0.phase != .ended && $0.agent != .shell }
        let byTTY = Dictionary(grouping: active, by: \.tty)
        // Claude and Antigravity can change models before their next logged turn.
        let candidates = targets.compactMap { live -> AgentSession? in
            let session = live.session, value = values[live.id]
            guard session.agent != .shell, byTTY[session.tty]?.count == 1,
                  session.agent != .codex || value?.model == nil || value?.reasoningEffort == nil || value?.serviceTier == nil,
                  let current = sessions[live.id], current.tty == session.tty, current.started == session.started,
                  remoteCanRead(current) else { return nil }
            return current
        }
        let unread = candidates.filter { groupStatusScreen($0) == nil }
        for host in ScreenHost.allCases {
            guard !Task.isCancelled else { return values }
            await readGroupStatusBatch(unread.filter { $0.terminal == host.kind }, host: host)
        }
        for session in candidates {
            guard let current = sessions[session.id], current.phase != .ended, current.tty == session.tty,
                  current.providerID == session.providerID, current.screenHandle == session.screenHandle,
                  let frame = groupStatusScreen(current),
                  let displayed = SessionGroupModelSettings.terminalDisplay(frame.raw, agent: current.agent, at: frame.observedAt) else { continue }
            values[session.id] = values[session.id]?.mergingDisplay(displayed) ?? displayed
        }
        return values
    }

    func finishSubgroupDissolution() throws {
        let key = "pendingSubgroupDissolution"
        guard let raw = store.value(key), let id = UUID(uuidString: raw) else { return }
        if try !SessionGroupStore(directory: paths.directory).load().contains(where: { $0.id == id }) {
            try groupMailbox().retireSubgroup(id)
            let previous = try groupOrchestration()
            var state = previous
            state.retireSubgroup(id)
            if state != previous { try saveGroupOrchestration(state) }
            else { refreshGroupWaits() }
        }
        try store.set(key, "")
    }

    func manageSubgroup(_ object: JSONObject, source: SessionGroup, actor: UUID,
                                groups: [SessionGroup], observed: [SessionGroupLiveSession]) throws -> JSONObject {
        try finishSubgroupDissolution()
        let groupStore = SessionGroupStore(directory: paths.directory)
        let appointed = try GroupWaitRequest.uuid(object, "leaderMemberID")
        let target = try GroupWaitRequest.uuid(object, "subgroupID")
        let action = object["action"] as? String
        var next = groups
        var result: SessionGroup
        if action == "create" {
            guard target == nil, let name = object["name"] as? String,
                  let strings = object["memberIDs"] as? [String] else { throw RemoteHTTPError(400, "name과 memberIDs를 지정해주세요.") }
            let ids = strings.compactMap(UUID.init(uuidString:))
            guard ids.count == strings.count else { throw RemoteHTTPError(400, "memberIDs에는 UUID를 지정해주세요.") }
            result = try source.formingSubgroup(name: name, memberIDs: ids, leader: actor, appointed: appointed)
            let existing = groups.filter { $0.subgroupParentID == source.id && $0.name == result.name }
            if let saved = existing.first {
                guard existing.count == 1, Set(saved.members.map(\.id)) == Set(ids), saved.leaderMemberIDs == result.leaderMemberIDs else {
                    throw RemoteHTTPError(409, "같은 이름의 서브그룹이 있습니다. get_group_topology에서 확인해주세요.")
                }
                result = saved
            } else { next.append(result) }
        } else {
            guard let target, let action, ["appoint", "dismiss", "dissolve"].contains(action),
                  object["name"] == nil, object["memberIDs"] == nil else { throw RemoteHTTPError(400, "서브그룹 ID와 유효한 action을 지정해주세요.") }
            guard let index = next.firstIndex(where: { $0.id == target }) else {
                if action == "dissolve", appointed == nil { return ["changed": false, "subgroupID": target.uuidString, "dissolved": true] }
                throw RemoteHTTPError(404, "서브그룹을 찾을 수 없습니다.")
            }
            guard source.managedSubgroups(for: actor, in: groups).contains(target) else { throw RemoteHTTPError(403, "담당하는 서브그룹을 선택해주세요.") }
            result = next[index]
            let changingSessions = result.members.compactMap { SessionGroupMatching.connection($0, in: observed)?.id }
            guard groupWorkerActions.isDisjoint(with: changingSessions),
                  !groupClearActive(target), try !activeGroupMailboxMessages.contains(where: { try groupMailbox().message($0)?.groupID == target }) else {
                throw RemoteHTTPError(409, "서브그룹에서 전송 또는 초기화 중입니다. 완료 후 다시 시도해주세요.")
            }
            if action == "dissolve" {
                guard appointed == nil else { throw RemoteHTTPError(400, "dissolve에는 leaderMemberID를 생략해주세요.") }
                next = try SessionGroup.dissolvingSubgroup(result, in: groups)
            } else {
                guard let appointed, result.members.contains(where: { $0.id == appointed }) else {
                    throw RemoteHTTPError(400, "서브그룹에 속한 leaderMemberID를 지정해주세요.")
                }
                result = action == "appoint" ? result.addingLeader(appointed) : result.removingLeader(appointed)
                next[index] = result
            }
        }
        if next != groups {
            if action == "dissolve" { try store.set("pendingSubgroupDissolution", result.id.uuidString) }
            try groupStore.save(next, expected: groups)
            if action == "dissolve" { try finishSubgroupDissolution() }
            refreshSessionGroupBadges()
        }
        return ["changed": next != groups, "subgroupID": result.id.uuidString, "name": result.name,
                "dissolved": action == "dissolve", "leaderMemberIDs": action == "dissolve" ? [] : result.leaderMemberIDs.map(\.uuidString)]
    }
}
