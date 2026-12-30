import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    func wakeGroupMailbox(_ sessionID: String) {
        guard !remoteInputStopped,
              groupMailboxTask != nil || (try? groupMailboxStore?.hasNotificationWork) == true else { return }
        groupMailboxIdleSessions[sessionID] = (UUID(), .distantPast)
        scheduleGroupMailboxDelivery()
    }

    func scheduleGroupMailboxDelivery() {
        guard !remoteInputStopped else { return }
        if groupMailboxTask != nil { groupMailboxSignal.notify(); return }
        let change = groupMailboxSignal.observe(initiallyPending: false)
        groupMailboxTask = Task { @MainActor [weak self] in
            let observer = NotificationCenter.default.addObserver(forName: AutomationIPC.hostRecovered, object: nil, queue: nil) { [weak self] notification in
                guard notification.object as? AutomationIPC === AutomationIPC.shared,
                      let host = notification.userInfo?["host"] as? String else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.groupMailboxTask != nil else { return }
                    for session in self.sessions.values where session.phase != .ended && ScreenHost(kind: session.terminal)?.title == host {
                        self.wakeGroupMailbox(session.id)
                    }
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            while !Task.isCancelled {
                guard let self else { return }
                var delay = self.groupMailboxPollInterval
                do {
                    let box = try self.groupMailbox()
                    let ttl = TimeInterval(self.groupMessageTTLMinutes * 60)
                    var expiration = try box.nextExpiration(ttl: ttl)
                    if let due = expiration, due <= Date() {
                        try box.expireUnconfirmed(createdThrough: Date().addingTimeInterval(-ttl))
                        expiration = try box.nextExpiration(ttl: ttl)
                        self.refreshGroupWaits()
                        self.publish()
                    }
                    let canRecover = !self.snapshot.paused && Date().timeIntervalSince(self.groupRecoveryAt) >= 5
                    let hasWork = try box.hasNotificationWork || box.hasPendingReceipts || box.hasAbsentSenders
                    let hasQuestions = try (canRecover || !hasWork) && box.hasOutstandingQuestions
                    let hasDelivery = hasWork || hasQuestions
                    guard hasDelivery || expiration != nil else {
                        self.groupMailboxIdleSessions.removeAll()
                        self.groupMailboxTask = nil
                        return
                    }
                    if !hasDelivery, let expiration { delay = max(0.1, expiration.timeIntervalSinceNow) }
                    if canRecover {
                        self.groupRecoveryAt = Date()
                        if hasQuestions { await self.recoverGroupQuestions(box) }
                    }
                    if hasDelivery { try await self.deliverGroupMailboxNotifications() }
                    if let expiration { delay = min(delay, max(0.1, expiration.timeIntervalSinceNow)) }
                } catch {
                    guard !Task.isCancelled else { return }
                    delay = min(10, max(3, self.groupMailboxPollInterval))
                    let reason = error.localizedDescription
                    if self.groupMailboxLastFailure?.reason != reason || Date().timeIntervalSince(self.groupMailboxLastFailure?.at ?? .distantPast) >= 60 {
                        self.groupMailboxLastFailure = (reason, Date())
                        self.log(AuditEvent(sessionID: "", summary: "그룹 수신함 전달 재시도", outcome: reason,
                                            source: "세션 그룹", tool: "group_mailbox"))
                    }
                }
                await change.waitForChange(timeout: delay)
            }
        }
    }

    private func recoverGroupQuestions(_ box: SessionGroupMailbox) async {
        guard !remoteInputStopped, let groups = try? SessionGroupStore(directory: paths.directory).load(),
              let questions = try? box.outstandingQuestions(in: groups), !questions.isEmpty,
              let live = try? await sessionGroupSessions() else { return }
        let reader = groupTranscriptReader
        let destinations = Dictionary(grouping: questions, by: \.recipientID)
        for group in groups {
            let members = Set(group.members.map(\.id))
            for member in group.members {
                guard let pending = destinations[member.id]?.filter({ $0.groupID == group.id && members.contains($0.senderID) }), !pending.isEmpty,
                      let candidate = SessionGroupMatching.match(member, in: live),
                      let conversation = candidate.conversationID else { continue }
                if candidate.session.agent == .claude {
                    let turns = await Task.detached(priority: .utility) { reader.groupTurns(candidate) }.value
                    guard !Task.isCancelled, !remoteInputStopped, !snapshot.paused else { return }
                    for question in pending {
                        let reminder = try? box.message(sourceKey: "followup:" + question.id.uuidString)
                        for source in [question, reminder].compactMap({ $0 }) {
                            guard let observed = turns[source.id],
                                  let turn = try? box.recoveryTurn(source.id, promptAt: observed.date, fallback: observed.response.id) else { continue }
                            receiveGroupTurn(conversation: conversation, turn: turn, prompt: observed.prompt, response: observed.response.originalResponse)
                        }
                    }
                }
                guard !Task.isCancelled, !remoteInputStopped, !snapshot.paused,
                      let session = sessions[candidate.id], !session.pendingInTerminal,
                      session.phase == .idle || (session.phase == .unknown && candidate.claudeRegisteredStatus == "idle"),
                      !["busy", "waiting"].contains(candidate.claudeRegisteredStatus ?? ""),
                      !groupClearActive(group.id), !userInputHasPriority(session.id) else { continue }
                let cutoff = Date().addingTimeInterval(-groupMailboxReminderInterval)
                for question in pending where question.acknowledgedAt != nil {
                    if (try? box.remindIfDue(question, before: cutoff)) == true { break }
                }
            }
        }
    }

    private func interruptForUrgentPermission(_ message: SessionGroupMessage, observed: [SessionGroupLiveSession]) async throws {
        guard message.urgentPermission,
              let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == message.groupID }),
              let recipient = group.members.first(where: { $0.id == message.recipientID }),
              let live = SessionGroupMatching.match(recipient, in: observed), let conversation = UUID(uuidString: recipient.conversationID),
              live.conversationID.flatMap(UUID.init(uuidString:)) == conversation,
              let session = sessions[live.id], session.phase == .working || live.claudeRegisteredStatus == "busy" else { return }
        let box = try groupMailbox()
        func valid() throws -> Bool {
            guard !snapshot.paused, !remoteInputStopped, try clearAllowsDelivery(message),
                  !codexAccountInputHeld(live.id), !changingGoals.contains(live.id), !sendingMessages.contains(live.id),
                  let now = sessions[live.id], now.started == session.started, now.tty == session.tty, now.phase == .working,
                  !now.pendingInTerminal, !nativeUserInputHasPriority(live.id),
                  let current = try box.message(message.id), current.urgentPermission, current.acknowledgedAt == nil,
                  let currentGroup = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == group.id }),
                  currentGroup.members.contains(recipient), currentGroup.canDirect(recipient.id, worker: message.senderID),
                  let assignment = try groupOrchestration().current(groupID:group.id, workerMemberID:message.senderID),
                  assignment.parentMemberID == recipient.id, assignment.status == .working,
                  let question = assignment.question, question.isPermission,
                  message.sourceKey == "question:" + assignment.id.uuidString + ":" + question.id,
                  let worker = sessions[assignment.workerSessionID], worker.phase == .approval,
                  let pending = delegablePermission(worker, task: assignment), question.matches(pending) else { return false }
            return true
        }
        guard try valid(), groupMessageMayInterrupt(live), !(await userInputHasPriority(live.id, backgroundOnly:true)) else { return }
        let frame = try await remoteTerminal(sessionID:live.id, realtime:true, textOnly:true, requireFresh: true)
        guard frame.inputReason == nil, frame.outputReason == nil,
              !RemoteMessageReadiness.hasMenu(frame.screen, agent:session.agent),
              (session.agent == .claude ? ClaudeComposerReadiness.emptyInterruptComposer(frame.screen) : Self.emptyGroupComposer(frame.screen, agent:session.agent)),
              ActivityDetector.nonemptyTail(frame.screen).suffix(8).joined(separator:" ").range(of:#"(?i)esc(?:ape)? to (?:interrupt|stop|cancel)"#,options:.regularExpression) != nil,
              try valid(), try box.reservePermissionInterrupt(message.id) else { return }
        do {
            _ = try await remoteInput(["sessionID":live.id, "revision":frame.revision, "kind":"escape"], automaticAuthorization: {
                guard try valid(), self.groupMessageMayInterrupt(live) else {
                    throw RemoteHTTPError(409, "권한 요청이나 그룹장 상태가 바뀌었습니다.", diagnostics: ["delivery": "not_started"])
                }
            }, authorizationSource:"긴급 그룹 권한 요청", backgroundOnly:true)
        } catch {
            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" {
                try box.releaseUnsentPermissionInterrupt(message.id)
            }
        }
    }

    private func deliverGroupMailboxNotifications() async throws {
        guard !snapshot.paused, !remoteInputStopped else { return }
        if Date().timeIntervalSince(groupHousekeepingAt) >= groupMailboxHousekeepingInterval {
            groupHousekeepingAt = Date()
            parkMessagesForRemovedMembers()
            try groupMailbox().recordHeldEvents()
            notifyStalledSenders()
        }
        let box = try groupMailbox()
        let overdue = try box.overdueReceipts()
        let idle = groupMailboxIdleSessions.filter { $0.value.retryAt <= Date() }
        let observed: [SessionGroupLiveSession]
        let heads: [SessionGroupMessage]
        if overdue.isEmpty {
            heads = try box.heads()
            let now = Date()
            guard heads.contains(where: { $0.nextAttemptAt <= now || (!idle.isEmpty && $0.lastResult == "not_started") }) else { return }
            observed = try await sessionGroupSessions()
        } else {
            observed = try await sessionGroupSessions()
            await verifyGroupReceipts(overdue, observed: observed)
            heads = try box.heads()
        }
        var eligible: [UUID: [UUID: String]] = [:]
        let groups = try SessionGroupStore(directory: paths.directory).load()
        if !idle.isEmpty {
            for group in groups {
                for member in group.members {
                    let runtime = SessionGroupMatching.match(member, in: observed)?.id ?? member.runtimeID
                    if let runtime, idle[runtime] != nil { eligible[group.id, default: [:]][member.id] = runtime }
                }
            }
        }
        let dueAt = Date()
        for selected in heads where selected.nextAttemptAt <= dueAt ||
            (selected.lastResult == "not_started" && eligible[selected.groupID]?[selected.recipientID] != nil) {
            guard !Task.isCancelled, !remoteInputStopped else { return }
            guard activeGroupMailboxMessages.insert(selected.id).inserted else { continue }
            defer { activeGroupMailboxMessages.remove(selected.id) }
            if selected.urgentPermission { try? await interruptForUrgentPermission(selected, observed: observed) }
            let receiptDue = Date().addingTimeInterval(groupMailboxReceiptGrace)
            let group = selected.plainMessage && selected.priority == .normal ? groups.first { $0.id == selected.groupID } : nil
            guard let delivery = try box.claimDelivery(selected, retryAt: receiptDue, group: group) else { continue }
            let message = delivery.head
            let others = delivery.others.map(\.id)
            activeGroupMailboxMessages.formUnion(others)
            defer { activeGroupMailboxMessages.subtract(others) }
            var retryAt: Date?
            do {
                try await sendGroupMailboxNotice(delivery, observed: observed)
            } catch {
                let http = error as? RemoteHTTPError
                let ipc = error as? AutomationIPC.Failure
                let admissionHeld = ipc == .busy || ipc == .open || error is AutomationIPC.InputNotStarted || error is AutomationIPC.ReadNotStarted
                if admissionHeld || http?.diagnostics?["delivery"] == "not_started" {
                    let shortRetry = admissionHeld || http?.diagnostics?["retryable"] == "true" ||
                        message.urgentPermission || message.sourceKey?.hasPrefix(SessionGroupMailbox.priorityPrefix) == true ||
                        message.sourceKey?.hasPrefix("userButton:rename:") == true
                    let held = !shortRetry && recipientWakesLoop(message, observed: observed)
                    let delay = held ? groupMailboxHeldFallback : min(10, max(3, groupMailboxPollInterval))
                    let due = Date().addingTimeInterval(delay)
                    try box.finishDelivery(delivery, result: "not_started", error: error.localizedDescription, retryAt: due)
                    retryAt = due
                } else {
                    try box.finishDelivery(delivery, result: "direct_unknown", error: error.localizedDescription, retryAt: receiptDue)
                }
                settleMailboxWake()
                continue
            }
            // Look for positive evidence on the next pass, even during a long turn.
            // A negative check must still respect the full loss-detection grace.
            let earlyReceipt = message.kind == .message &&
                group?.members.contains { $0.id == message.recipientID && $0.agent == .codex } == true
            let checkAt = earlyReceipt ? min(receiptDue, Date().addingTimeInterval(groupMailboxPollInterval)) : receiptDue
            try box.finishDelivery(delivery, result: "direct_submitted", retryAt: checkAt)
            settleMailboxWake()

            func settleMailboxWake() {
                guard let runtime = eligible[selected.groupID]?[selected.recipientID],
                      let wake = idle[runtime], groupMailboxIdleSessions[runtime]?.generation == wake.generation else { return }
                if let retryAt { groupMailboxIdleSessions[runtime] = (wake.generation, retryAt) }
                else { groupMailboxIdleSessions.removeValue(forKey: runtime) }
            }
        }
    }

    private func notifyStalledSenders() {
        guard let box = try? groupMailbox(),
              let stalled = try? box.stalledForSenders(createdBefore: Date().addingTimeInterval(-groupStallNoticeAfter), uncertainBefore: Date().addingTimeInterval(-60)),
              !stalled.isEmpty else { return }
        let groups = (try? SessionGroupStore(directory: paths.directory).load()) ?? []
        for message in stalled { noticeStalledSender(message, groups: groups) }
    }

    /// Whether the recipient is in a state that ends with an idle signal (`presentPhase` or a Claude hook).
    private func recipientWakesLoop(_ message: SessionGroupMessage, observed: [SessionGroupLiveSession]) -> Bool {
        guard let groups = try? SessionGroupStore(directory: paths.directory).load(),
              let recipient = groups.first(where: { $0.id == message.groupID })?.members.first(where: { $0.id == message.recipientID }),
              let live = SessionGroupMatching.match(recipient, in: observed), let session = sessions[live.id] else { return false }
        if let status = live.claudeRegisteredStatus, ["busy", "waiting"].contains(status) { return true }
        return [.working, .approval, .input].contains(session.phase) || session.pendingInTerminal
    }

    private func parkMessagesForRemovedMembers() {
        guard let box = try? groupMailbox(), let groups = try? SessionGroupStore(directory: paths.directory).load(),
              !groups.isEmpty else { return }
        let members = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, Set($0.members.map(\.id))) })
        for (groupID, memberIDs) in members { try? box.reconcileSenders(group: groupID, members: memberIDs) }
        guard let orphaned = try? box.queuedForMissingRecipients(members: members), !orphaned.isEmpty else { return }
        for message in orphaned {
            let group = groups.first { $0.id == message.groupID }
            let reason = group == nil ? "그룹이 삭제되어 전달하지 않고 수신함에 보관했습니다."
                                      : "받을 구성원이 그룹에서 빠져 전달하지 않고 수신함에 보관했습니다."
            guard (try? box.park(message.id, reason: reason)) != nil else { continue }
            let notified = group.flatMap { noticeRemovedRecipient(message, group: $0, box: box) }
            log(AuditEvent(sessionID: "", summary: "세션 그룹 메시지 \(message.id.uuidString.prefix(8))",
                           outcome: "그룹 메시지 전달 중단", source: "세션 그룹", tool: "group_mailbox",
                           request: reason + (notified.map { " \($0)에게 알렸습니다." } ?? " 알릴 구성원이 없습니다.")))
        }
    }

    /// Returns who was told: the sender, or a leader when the sender left the group too.
    private func noticeRemovedRecipient(_ message: SessionGroupMessage, group: SessionGroup, box: SessionGroupMailbox) -> String? {
        guard ![.notice, .waitNotice].contains(message.kind) else { return nil }
        let senderStays = group.members.contains { $0.id == message.senderID }
        guard let target = senderStays ? message.senderID
                : group.leaderMemberIDs.first(where: { id in group.members.contains { $0.id == id } }) else { return nil }
        let key = "removed:" + message.id.uuidString
        guard (try? box.message(sourceKey: key)) == nil else { return senderStays ? "보낸 구성원" : "그룹장" }
        let whose = senderStays ? "보낸 메시지" : "그룹에서 빠진 구성원 \(message.senderID.uuidString.prefix(8))이 보낸 메시지"
        let text = "[AutoApprove 전달 중단] \(whose)(messageID \(message.id.uuidString), \(message.kind.rawValue))를 받을 구성원 "
            + "\(message.recipientID.uuidString.prefix(8))이 그룹에서 빠져 전달하지 않았습니다. 메시지는 수신함에 보관했고 get_group_messages로 읽을 수 있습니다. "
            + "내용이 아직 필요하면 지금 그룹 구성원 가운데 맡을 구성원에게 다시 보내세요."
        guard (try? box.enqueue(groupID: group.id, senderID: target, recipientID: target, kind: .notice, text: text, sourceKey: key)) != nil else { return nil }
        return senderStays ? "보낸 구성원" : "그룹장"
    }

    private func noticeStalledSender(_ message: SessionGroupMessage, groups: [SessionGroup]) {
        let uncertain = message.lastResult == "direct_unknown"
        let key = (uncertain ? "uncertain:" : "stalled:") + message.id.uuidString
        guard [.question, .reply, .message].contains(message.kind), message.senderID != message.recipientID,
              let group = groups.first(where: { $0.id == message.groupID }),
              group.members.contains(where: { $0.id == message.senderID }),
              let box = try? groupMailbox(), (try? box.message(sourceKey: key)) == nil else { return }
        let recipient = group.members.first { $0.id == message.recipientID }?.diagnosticLabel ?? message.recipientID.uuidString
        if uncertain {
            let reason = message.lastError ?? "입력 결과를 확인할 수 없습니다."
            let text = "[AutoApprove 수신 확인 지연] " + recipient + "에게 보낸 메시지 " + message.id.uuidString +
                "의 입력 결과를 확인하고 있습니다. " + reason +
                " 같은 질문을 다시 보내지 마세요. 받는 구성원은 get_group_messages에서 원문을 읽고 수신 확인 또는 회신할 수 있습니다."
            _ = try? box.enqueue(groupID: group.id, senderID: message.senderID, recipientID: message.senderID,
                                 kind: .notice, text: text, sourceKey: key)
            return
        }
        let minutes = max(1, Int(Date().timeIntervalSince(message.createdAt) / 60))
        let reason = message.lastResult == "undelivered"
            ? "입력한 메시지가 여러 번 대화에 들어가지 않아 자동 입력을 멈췄습니다"
            : (message.lastError.flatMap { $0.isEmpty ? nil : $0 } ?? "받는 구성원의 앞선 메시지가 아직 전달되지 않아 순서를 기다리고 있습니다")
        let text = "[AutoApprove 전달 지연] 보낸 메시지(messageID \(message.id.uuidString), \(message.kind.rawValue))가 '\(recipient)'에게 \(minutes)분째 입력되지 않았습니다. 사유: \(reason) "
            + "메시지는 수신함에 보관되어 있고, 받는 쪽 입력창이 비면 자동으로 전달됩니다. 같은 내용을 다시 보내지 마세요. 진행에 꼭 필요하면 사용자에게 알리세요."
        _ = try? box.enqueue(groupID: group.id, senderID: message.senderID, recipientID: message.senderID, kind: .notice, text: text,
                             sourceKey: key)
    }

    public nonisolated static func composerHoldReason(_ screen: String, agent: AgentKind, inputReason: String?) -> String {
        if let inputReason, !inputReason.isEmpty { return "터미널이 입력을 받을 수 없음(\(inputReason))" }
        if RemoteMessageReadiness.hasMenu(screen, agent: agent) { return "선택지나 확인 화면이 열려 있음" }
        if ActivityDetector.detect(screen, agent: agent).phase == .working { return "세션이 작업 중임" }
        if agent == .claude, ClaudeComposerReadiness.framedCandidate(screen) != nil {
            return "Claude 추천 문구와 작성 중인 글을 구분할 수 없음"
        }
        let markers = agent == .codex ? "›»" : "❯"
        let rows = ActivityDetector.nonemptyTail(screen)
        if let index = rows.lastIndex(where: { $0.first.map(markers.contains) == true }) {
            let text = agent == .codex ? ActivityDetector.codexComposer(rows, at: index).text :
                String(rows[index].dropFirst()).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty && !ActivityDetector.isPlaceholder(text, agent: agent) { return "입력창에 작성 중인 글이 있음" }
        }
        return "입력창 모양을 판독하지 못함"
    }

    /// The most recent turn can already be a later message. Check each original
    /// conversation once before checking for loss or retrying any of its inputs.
    func recoverCodexGroupReceipts(_ due: [SessionGroupMailbox.DueReceipt], live: SessionGroupLiveSession,
                                   box: SessionGroupMailbox) async -> Set<UUID> {
        guard live.session.agent == .codex, !live.providerIdentityAmbiguous,
              let thread = live.conversationID, UUID(uuidString: thread) != nil,
              let home = live.providerHome, home.hasPrefix("/") else { return [] }
        var sent: [UUID: Date] = [:], heads: [UUID: UUID] = [:]
        for entry in due where !activeGroupMailboxMessages.contains(entry.id) {
            guard let message = try? box.message(entry.id), message.acknowledgedAt == nil,
                  message.kind == .message || (message.kind == .notice && message.sourceKey?.hasPrefix("followup:") != true),
                  let date = try? box.submittedAt(message.id), let head = try? box.submissionHead(message.id) else { continue }
            sent[head] = date
            heads[message.id] = head
        }
        guard !sent.isEmpty else { return [] }
        let location = CodexThreadLocation(threadID: thread.lowercased(),
            database: URL(fileURLWithPath: home).appendingPathComponent("thread_history_1.sqlite").path)
        guard let evidence = try? await Task.detached(priority: .utility, operation: { [sent] in
            try CodexTurnReader.groupReceipts(location, submitted: sent)
        }).value, !Task.isCancelled, !remoteInputStopped else { return Set(heads.keys) }
        var received = false
        for (id, receipt) in evidence.found {
            guard (try? box.submittedAt(id)) == sent[id],
                  (try? box.confirmedPrompt(id, conversation: thread, prompt: receipt.prompt)) == true else { continue }
            receiveGroupTurn(conversation: thread, turn: "codex:" + receipt.turn, prompt: receipt.prompt, response: nil)
            received = true
        }
        if received { wakeGroupMailbox(live.id) }
        return Set(heads.compactMap { id, head in
            guard let date = sent[head] else { return id }
            return evidence.found[head] != nil || evidence.inconclusive.contains(head) ||
                Date().timeIntervalSince(date) < groupMailboxReceiptGrace ? id : nil
        })
    }

    private func verifyGroupReceipts(_ messages: [SessionGroupMailbox.DueReceipt], observed: [SessionGroupLiveSession]) async {
        guard let box = try? groupMailbox() else { return }
        let groups = (try? SessionGroupStore(directory: paths.directory).load()) ?? []
        let recipients = Dictionary(grouping: messages, by: \.groupID).mapValues { Set($0.map(\.recipientID)) }
        var matches: [UUID: [UUID: SessionGroupLiveSession]] = [:]
        for group in groups {
            guard let due = recipients[group.id] else { continue }
            for member in group.members where due.contains(member.id) {
                matches[group.id, default: [:]][member.id] = SessionGroupMatching.match(member, in: observed)
            }
        }
        var protected = Set<UUID>()
        for (group, due) in Dictionary(grouping: messages, by: \.groupID) {
            for (recipient, items) in Dictionary(grouping: due, by: \.recipientID) {
                guard let live = matches[group]?[recipient], live.session.agent == .codex else { continue }
                protected.formUnion(await recoverCodexGroupReceipts(items, live: live, box: box))
            }
        }
        var deferred: [(SessionGroupMailbox.DueReceipt, Date)] = []
        defer { try? box.deferReceipts(deferred) }
        for message in messages {
            guard !Task.isCancelled, !remoteInputStopped else { return }
            if activeGroupMailboxMessages.contains(message.id) { continue }
            if message.lastResult == "direct_attempting" {
                do {
                    if try box.submittedAt(message.id) == nil {
                        try box.noteAttempt(message.id, result: "not_started", retryAt: Date(), increment: -1)
                        continue
                    }
                } catch { continue }
            }
            let later = Date().addingTimeInterval(groupMailboxReceiptGrace)
            guard !protected.contains(message.id), let live = matches[message.groupID]?[message.recipientID],
                  let session = sessions[live.id] else {
                deferred.append((message, later))
                continue
            }
            switch await groupReceiptEvidence(message.id, live: live, session: session) {
            case .received: break
            case .unknown: deferred.append((message, later))
            case .lost:
                if (try? box.requeueLostSubmission(message.id, attemptLimit: groupMailboxDirectAttemptLimit)) == false,
                   let parked = try? box.message(message.id), parked.lastResult == "undelivered" {
                    log(AuditEvent(sessionID: session.id, summary: "세션 그룹 메시지 \(message.id.uuidString.prefix(8))",
                                   outcome: "그룹 메시지 자동 전달 중단", source: "세션 그룹", tool: "group_mailbox",
                                   request: parked.lastError))
                    noticeStalledSender(parked, groups: groups)
                }
            }
        }
    }

    private func groupReceiptEvidence(_ messageID: UUID, live: SessionGroupLiveSession, session: AgentSession) async -> GroupReceiptEvidence {
        // A later, unrelated turn cannot prove that a server-queued input was lost.
        let submissionID: UUID
        if session.agent == .codex {
            guard let box = try? groupMailbox(), let head = try? box.submissionHead(messageID),
                  (try? box.hasCodexQueueReservation(head)) == false else { return .unknown }
            submissionID = head
        } else { submissionID = messageID }
        if session.agent == .agy {
            guard let conversation = live.conversationID,
                  let turn = await Task.detached(priority: .utility, operation: {
                      AgyTranscript.finalTurn(conversation: conversation, messageID: messageID)
                  }).value, SessionGroupMessage.terminalMessageID(turn.prompt) == messageID,
                  let box = try? groupMailbox() else { return .unknown }
            do {
                if try box.confirmedPrompt(messageID, conversation: live.id, prompt: turn.prompt) {
                    try box.recordSubmission(messageID, conversation: conversation, prompt: turn.prompt)
                }
                guard try box.confirmedPrompt(messageID, conversation: conversation, prompt: turn.prompt) else { return .unknown }
                receiveGroupTurn(conversation: conversation, turn: conversation + ":" + String(turn.step), prompt: turn.prompt, response: turn.answer)
                return try box.message(messageID)?.acknowledgedAt != nil ? .received : .unknown
            } catch { return .unknown }
        }
        if session.agent == .claude, let conversation = live.conversationID {
            let reader = groupTranscriptReader
            if let turn = await Task.detached(priority: .utility, operation: { reader.groupTurns(live)[messageID] }).value,
               let box = try? groupMailbox(), (try? box.confirmedPrompt(messageID, conversation: conversation, prompt: turn.prompt)) == true,
               let id = try? box.recoveryTurn(messageID, promptAt: turn.date, fallback: turn.response.id) {
                receiveGroupTurn(conversation: conversation, turn: id, prompt: turn.prompt, response: turn.response.originalResponse)
                if (try? box.message(messageID))?.acknowledgedAt != nil { return .received }
            }
        }
        if session.agent == .claude, let conversation = live.conversationID,
           ![.working, .approval, .ended].contains(session.phase), !session.pendingInTerminal,
           !snapshot.paused, !remoteInputStopped, !automaticInputBusy(session.id),
           let host = ScreenHost(kind: session.terminal), screenConnections[host]?.enabled == true,
           let adapter = screenAdapters[host], adapter.checkedTypeLine != nil,
           let text = try? groupMailbox().pendingEnterPrompt(messageID, conversation: conversation),
           SessionGroupMessage.terminalMessageID(text) == messageID, sendingMessages.insert(session.id).inserted {
            defer { sendingMessages.remove(session.id) }
            let reader = singleProcessReader
            if let records = try? await Task.detached(operation: { try reader(session.pid) }).value,
               records.contains(where: { $0.key == session.id && $0.agent == .claude && "/dev/" + $0.tty == session.tty && $0.isForeground }) {
                let target = ScreenTarget(tty: session.tty, handle: session.screenHandle, jobPIDs: [session.pid], sourcePID: session.pid, sourceStarted: session.started)
                if await submitRemainingClaudeDraft(text, session: session, live: live, target: target, adapter: adapter, messageID: messageID) != nil { return .unknown }
            }
        }
        guard ![.working, .approval, .input, .ended].contains(session.phase), !session.pendingInTerminal,
              !automaticInputBusy(session.id), !userInputHasPriority(session.id),
              let frame = try? await remoteTerminal(sessionID: session.id, realtime: true, textOnly: true, requireFresh: true),
              frame.inputReason == nil,
              session.agent == .codex ? CodexStatusIdentity.canQuery(frame.screen) : ClaudeComposerReadiness.isEmpty(frame.screen) else { return .unknown }
        guard let box = try? groupMailbox(), let current = try? box.message(messageID) else { return .unknown }
        if current.acknowledgedAt != nil { return .received }
        switch session.agent {
        case .claude:
            return .lost
        case .codex:
            guard let entry = codexTurns[session.id], let submitted = try? box.submittedAt(messageID),
                  entry.1 > submitted.addingTimeInterval(groupMailboxPollInterval) else { return .unknown }
            if entry.0.userPrompt.flatMap(SessionGroupMessage.terminalMessageID) == submissionID { return .unknown }
            return .lost
        default: return .unknown
        }
    }

    static func canAddressGroupMember(_ member: SessionGroupMember, live: SessionGroupLiveSession?) -> Bool {
        guard let live else { return false }
        if let id = UUID(uuidString: member.conversationID) { return live.conversationID.flatMap(UUID.init(uuidString:)) == id }
        return member.agent == .agy && member.conversationID.isEmpty && live.conversationID == nil &&
            live.session.agent == .agy && member.runtimeID == live.id && member.cwd == live.session.cwd
    }

    nonisolated package static func mailboxIdentityIdleScreen(_ raw: String) -> Bool {
        ActivityDetector.detect(raw, agent: .codex).phase == .idle && CodexStatusIdentity.canQuery(raw) &&
            PromptDetector.detect(raw, agent: .codex) == nil
    }

    private func mailboxIdentityReady(_ original: AgentSession) async -> Bool {
        guard let live = sessions[original.id], live.pid == original.pid, live.started == original.started,
              live.tty == original.tty, live.cwd == original.cwd, live.terminal == original.terminal,
              !live.pendingInTerminal, live.pendingRequestID == nil else { return false }
        if live.phase == .idle { return true }
        guard live.phase == .unknown, !automaticInputBusy(live.id) else { return false }
        let started = Date(), verify = remoteProcessVerifier
        guard (try? await Task.detached(priority: .utility, operation: { try verify(live) }).value) == true,
              let frame = try? await remoteTerminal(sessionID: live.id, realtime: true, textOnly: true, requireFresh: true),
              frame.sessionID == live.id, frame.observedAt >= started, frame.outputReason == nil, frame.question == nil,
              Self.mailboxIdentityIdleScreen(frame.screen),
              let current = sessions[live.id], current.pid == live.pid, current.started == live.started,
              current.tty == live.tty, current.cwd == live.cwd, current.terminal == live.terminal,
              [.unknown, .idle].contains(current.phase), !current.pendingInTerminal, current.pendingRequestID == nil else { return false }
        return true
    }

    func sendGroupMailboxNotice(_ message: SessionGroupMessage, observed: [SessionGroupLiveSession],
                                manualQuestion: Bool) async throws {
        try await sendGroupMailboxNotice(.init(head: message, others: [], prompt: nil), observed: observed, manualQuestion: manualQuestion)
    }

    private func sendGroupMailboxNotice(_ delivery: SessionGroupMailbox.Delivery, observed: [SessionGroupLiveSession],
                                        manualQuestion: Bool = false) async throws {
        let message = delivery.head
        guard try clearAllowsDelivery(message) else { throw RemoteHTTPError(409, "그룹 초기화 중이어서 메시지를 수신함에 보관합니다.", diagnostics: ["delivery": "not_started"]) }
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == message.groupID }) else {
            throw RemoteHTTPError(409, "메시지의 원래 그룹이 없습니다.", diagnostics: ["delivery": "not_started"])
        }
        let messages = delivery.messages
        guard messages.allSatisfy({ item in group.members.contains { $0.id == item.senderID } }) else {
            throw RemoteHTTPError(409, "보낸 구성원이 그룹에 없어 전달을 보류했습니다.", diagnostics: ["delivery": "not_started"])
        }
        guard let recipient = group.members.first(where: { $0.id == message.recipientID }) else {
            throw RemoteHTTPError(409, "받을 구성원이 그룹에 없어 전달을 보류했습니다.", diagnostics: ["delivery": "not_started"])
        }
        guard let live = SessionGroupMatching.match(recipient, in: observed), Self.canAddressGroupMember(recipient, live: live),
              let current = sessions[live.id] else {
            if recipient.agent == .codex, let original = SessionGroupMatching.connection(recipient, in: observed),
               original.id == recipient.runtimeID, original.conversationID == nil,
               !original.providerIdentityAmbiguous, !manualQuestion,
               !group.members.contains(where: { $0.id != recipient.id && $0.runtimeID == original.id }),
               mailboxIdentityRetryAfter[original.id, default: .distantPast] <= Date(),
               await mailboxIdentityReady(original.session), mailboxIdentityRetryAfter[original.id, default: .distantPast] <= Date() {
                mailboxIdentityRetryAfter = mailboxIdentityRetryAfter.filter { $0.value > Date() }
                mailboxIdentityRetryAfter[original.id] = Date().addingTimeInterval(120)
                do {
                    // A mailbox retry must never put a modal in front of the message it is delivering.
                    _ = try await refreshSessionGroupMemberID(groupID: group.id, memberID: recipient.id, expectedGroup: group,
                        expectedRuntimeID: original.id, allowStatusCommand: false)
                } catch {
                    if pollTask != nil, tabConversationTask == nil, tabConversationRetryAfter[original.id, default: .distantPast] <= Date() {
                        refreshSessionGroupBadges()
                    }
                    throw RemoteHTTPError(409, "수신 탭의 세션 ID 갱신을 보류했습니다. " + error.localizedDescription, diagnostics: ["delivery": "not_started"])
                }
                throw RemoteHTTPError(409, "수신 탭의 세션 ID를 확인했습니다. 전달을 다시 시도합니다.", diagnostics: ["delivery": "not_started"])
            }
            let reason = SessionGroupMatching.connection(recipient, in: observed) == nil
                ? "연결된 실행 세션을 식별하지 못했습니다." : "터미널은 확인했지만 저장된 대화 ID를 검증하지 못했습니다."
            throw RemoteHTTPError(409, recipient.diagnosticLabel + " · " + reason, diagnostics: ["delivery": "not_started"])
        }
        if let key = message.sourceKey, key.hasPrefix("leaderHandoff:"),
           !group.isLeader(recipient.id) || live.conversationID.flatMap(UUID.init(uuidString:)) != UUID(uuidString: String(key.dropFirst("leaderHandoff:".count))) {
            try groupMailbox().noteAttempt(message.id, result: "superseded", retryAt: Date())
            throw RemoteHTTPError(409, "그룹장의 인계 대상 대화가 바뀌었습니다.", diagnostics: ["delivery": "not_started"])
        }
        if let key = message.sourceKey, key.hasPrefix(SessionGroupMailbox.priorityPrefix),
           let original = key.dropFirst(SessionGroupMailbox.priorityPrefix.count).split(separator: ":").first,
           try live.conversationID.flatMap(UUID.init(uuidString:)) != UUID(uuidString: String(original)) ||
            groupMailbox().pendingReplies(group: group.id, member: recipient.id, senders: group.members.map(\.id), limit: 1).isEmpty {
            try groupMailbox().noteAttempt(message.id, result: "superseded", retryAt: Date())
            throw RemoteHTTPError(409, "우선 회신을 요청한 대화가 교체되었습니다.", diagnostics: ["delivery": "not_started"])
        }
        let workingQueue = current.agent == .codex && message.plainMessage && current.phase == .working &&
            !backgroundComposerReady(live) && !manualQuestion
        if let prompt = delivery.prompt {
            guard current.agent == .codex, try SessionGroupMessage.codexBatch(messages, group: group)?.prompt == prompt else {
                throw RemoteHTTPError(409, "그룹 구성이 변경되어 전달을 다시 확인합니다.", diagnostics: ["delivery":"not_started"])
            }
        }
        func ready() async throws {
            let inputHasPriority = await userInputHasPriority(current.id, backgroundOnly: true)
            func hold(_ reason: String) -> RemoteHTTPError {
                RemoteHTTPError(409, reason, diagnostics: ["delivery": "not_started"])
            }
            guard try clearAllowsDelivery(message) else { throw hold("새 메시지는 세션 초기화 후 전달합니다.") }
            guard try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == group.id }) == group,
                  let now = sessions[current.id], now.phase != .ended else {
                throw hold("그룹 구성이나 수신 터미널이 변경되어 다시 확인하고 있습니다.")
            }
            guard !snapshot.paused, !remoteInputStopped else { throw hold("AutoApprove가 일시정지되어 전달을 기다립니다.") }
            guard !automaticInputBusy(now.id), !inputHasPriority else { throw hold("수신 탭에서 진행 중인 입력이 끝나기를 기다립니다.") }
            let screenDraft = now.agent == .claude && now.phase == .input && now.detail == "CLI 입력창에 내용이 있습니다. 터미널에서 확인해주세요." && live.claudeRegisteredStatus == "idle"
            guard now.phase != .approval, now.phase != .input || screenDraft, !now.pendingInTerminal else { throw hold("수신 탭의 질문 또는 승인 처리를 기다립니다.") }
            if workingQueue {
                guard now.phase == .working, now.osPermissionWaiting != true else { throw hold("수신 탭의 상태가 변경되었습니다.") }
                return
            }
            if message.deliversBody, now.phase == .working, !backgroundComposerReady(live) {
                _ = try? await remoteTerminal(sessionID:now.id,realtime:true,textOnly:true, requireFresh: true)
            }
            guard !message.deliversBody || now.phase != .working || backgroundComposerReady(live) && (live.claudeRegisteredStatus.map(ClaudeSessionRegistration.acceptsPrompt) ?? true) else { throw hold("수신 탭의 작업이 끝나기를 기다립니다.") }
        }
        try await ready()
        let prompt = delivery.prompt ?? message.terminalPrompt(senderTitle: group.members.first { $0.id == message.senderID }?.title ?? "", recipientAgent: current.agent)
        let box = try groupMailbox()
        guard try !box.hasCodexQueueReservation(message.id) else {
            throw RemoteHTTPError(409, "원래 Codex 대화의 접수 결과를 기다리고 있습니다.", diagnostics: ["delivery":"unknown"])
        }
        let clearRevision = messageClearRevisions[group.id]
        func preflight() async throws -> String? {
            let frame = try await self.remoteTerminal(sessionID: current.id, realtime: true, textOnly: true, requireFresh: true)
            var empty = current.agent == .codex ? CodexStatusIdentity.canQuery(frame.screen)
                : current.agent == .agy ? AgyComposerReadiness.isEmpty(frame.screen) : ClaudeComposerReadiness.isEmpty(frame.screen)
            if current.agent == .claude, let channel = live.claudePromptChannel {
                empty = try await self.managedClaudeComposerReady(channel: channel, conversation: live.conversationID, screen: frame.screen)
            } else if !empty, current.agent == .claude, current.terminal == .terminal, live.claudeRegisteredStatus == "idle",
               frame.inputReason == nil, self.screenAdapters[.terminal]?.checkedTypeLine != nil {
                empty = await ClaudeTerminalSuggestion.matches(screen: frame.screen, tty: current.tty)
            }
            let busyCodex = message.deliversBody && current.agent == .codex &&
                (ActivityDetector.detect(frame.screen, agent: .codex).phase != (workingQueue ? .working : .idle) ||
                    (workingQueue && PromptDetector.detect(frame.screen, agent: .codex) != nil))
            guard empty, !busyCodex, frame.inputReason == nil, !RemoteMessageReadiness.hasMenu(frame.screen, agent: current.agent) else {
                let reason = Self.composerHoldReason(frame.screen, agent: current.agent, inputReason: frame.inputReason)
                throw RemoteHTTPError(409, "대상의 빈 입력창을 확인하지 못해 메시지를 보관하고 있습니다. 사유: \(reason).", diagnostics: ["delivery": "not_started"])
            }
            try await ready()
            let box = try self.groupMailbox()
            try self.validateMessageQueue(group.id, revision: clearRevision)
            try box.transaction {
                let submitted = Date()
                let conversation = live.conversationID ?? live.id
                if !manualQuestion, !message.urgentPermission, try box.hasUrgentPermission(group:message.groupID, recipient:message.recipientID) {
                    throw RemoteHTTPError(409, "긴급 권한 요청을 먼저 전달합니다.", diagnostics:["delivery":"not_started", "retryable":"true"])
                }
                for item in messages {
                    let latest = try manualQuestion ? box.unansweredQuestion(item.id, in: item.groupID) : box.message(item.id)
                    guard let latest, manualQuestion || latest.acknowledgedAt == nil,
                          latest.acknowledgedAt != nil || submitted.timeIntervalSince(latest.createdAt) < TimeInterval(self.groupMessageTTLMinutes * 60),
                          latest.lastResult == (item.deliversBody ? "direct_attempting" : "attempting") else {
                        throw RemoteHTTPError(409, "메시지가 이미 처리되었습니다.",
                                              diagnostics: ["delivery": "not_started", "retryable": "true"])
                    }
                    if item.deliversBody { try box.recordSubmission(item.id, conversation: conversation, prompt: prompt, at: submitted) }
                }
            }
            if [.report, .choiceQuestion].contains(message.kind), message.sourceKey != nil,
               group.canDirect(message.recipientID, worker: message.senderID) {
                self.groupMailboxDelegations = self.groupMailboxDelegations.filter { Date().timeIntervalSince($0.value.at) < 600 }
                if let assignment = try self.groupOrchestration().assignments.first(where: { item in
                    guard item.groupID == group.id, item.workerMemberID == message.senderID, item.parentMemberID == message.recipientID else { return false }
                    return message.kind == .report ? message.sourceKey == "report:" + item.id.uuidString :
                        item.question.map { message.sourceKey == "question:" + item.id.uuidString + ":" + $0.id } == true
                }) {
                    let context = SessionGroupOrchestration.deliveryContext(group: group.name, kind: message.kind, permission: assignment.question?.isPermission == true)
                    self.groupMailboxDelegations[message.id] = (current.id, prompt, Date(), context)
                }
            }
            return frame.screen
        }
        // A working tab never gets keys. Only an empty, verified server queue may
        // accept one follow-up. Other providers still wait for the idle signal.
        if !workingQueue {
            do {
                try await sendGroupLine(current, text: prompt, groupTarget: live, manualQuestion: manualQuestion, preflight: preflight)
                return
            } catch let error as RemoteHTTPError where current.agent == .codex && current.terminal == .terminal &&
                    error.diagnostics?["delivery"] == "not_started" && error.diagnostics?["reason"] == "terminal_focus" {
                // The original conversation can also accept the message without changing focus.
            }
        }
        let destination: CodexReplyTarget
        do {
            guard let thread = live.conversationID, let home = live.providerHome else { throw GroupJobProvider.stale() }
            destination = try await questionTransport.prepareQueue(current, thread)
            guard destination.queueAvailable, destination.threadID == thread, destination.home == home else {
                throw AppError.message("원래 대화의 Codex 대기열 연결을 확인해주세요.")
            }
            try await codexQueue.validate(destination, current.cwd)
            let refreshed = try await readSessionGroupSessions(reconcile: false)
            guard let endpoint = SessionGroupMatching.match(recipient, in: refreshed),
                  endpoint.id == live.id, endpoint.conversationID == thread, endpoint.providerHome == home else { throw GroupJobProvider.stale() }
            if workingQueue, !(try await codexQueue.list(destination)).isEmpty {
                throw RemoteHTTPError(409, "수신 탭의 기존 Codex 대기 입력이 처리되기를 기다립니다.")
            }
            _ = try await preflight()
            try validateCodexQueueSession(current, threadID: thread)
            try Task.checkCancellation()
            guard !sendingMessages.contains(current.id), !remoteInputSessions.contains(current.id),
                  !groupStatusQueries.contains(current.id), !changingGoals.contains(current.id), !codexAccountInputHeld(current.id) else { throw GroupJobProvider.stale() }
            try box.reserveCodexQueue(message.id, runtime: current.id, destination: destination)
        } catch { throw Self.beforeTerminalWrite(error) }
        submittingGroupQueue[message.id] = group.id
        sendingMessages.insert(current.id)
        defer {
            submittingGroupQueue.removeValue(forKey: message.id)
            sendingMessages.remove(current.id)
        }
        let receipt: String
        do { receipt = try await codexQueue.enqueueMailbox(destination, prompt, message.id) }
        catch let failure as RemoteHTTPError where failure.diagnostics?["delivery"] == "not_started" {
            try box.forgetCodexQueue(message.id)
            throw failure
        } catch {
            throw RemoteHTTPError(409, "원래 Codex 대화의 접수 결과를 기다리고 있습니다.", diagnostics: ["delivery":"unknown"])
        }
        try box.confirmCodexQueue(message.id, receipt: receipt)
    }

    func groupOrchestration() throws -> SessionGroupOrchestration {
        if let cached = groupOrchestrationCache { return cached }
        var loaded = SessionGroupOrchestration()
        if let text = store.value(SessionGroupOrchestration.storeKey) {
            do { loaded = try JSONDecoder().decode(SessionGroupOrchestration.self, from: Data(text.utf8)) }
            catch { throw AppError.message("세션 그룹 작업 기록을 읽지 못했습니다. 기존 기록을 유지합니다.") }
        }
        groupOrchestrationCache = loaded
        return loaded
    }

    /// Read-only task history for the management window.
    public func sessionGroupAssignments() throws -> [SessionGroupAssignment] { try groupOrchestration().assignments }

    public func sessionGroupConversations(_ id: UUID) throws -> SessionGroupConversationPage {
        try groupMailbox().conversations(groupID: id)
    }

    /// Present existing evidence on the graph without running a terminal probe.
    public func sessionGroupOperations(_ group: SessionGroup) throws -> [UUID: SessionGroupMemberOperation] {
        sessionGroupOperations(group, inboxes: try groupMailbox().inboxOperations(groupID: group.id))
    }

    /// Combines inbox summaries (which a window may read on its own connection, off the main
    /// thread) with the engine's in-memory session state. Reads no storage.
    public func sessionGroupOperations(_ group: SessionGroup, inboxes: [UUID: SessionGroupMailbox.InboxOperation]) -> [UUID: SessionGroupMemberOperation] {
        let stopped = snapshot.paused || remoteInputStopped
        let evidence = groupConnectionObservation.map { Date().timeIntervalSince($0.at) < 120 ? $0.sessions : [] } ?? []
        let current = evidence.compactMap { observed -> SessionGroupLiveSession? in
            guard let live = sessions[observed.id], live.phase != .ended, !isBackgroundGroupSession(live), live.tty == observed.session.tty,
                  live.cwd == observed.session.cwd, live.codexApprovalBinding?.threadID == observed.session.codexApprovalBinding?.threadID,
                  !observed.codexIdentityFromMCP || groupMCPIdentity(for: live, home: observed.providerHome)?.conversationID ==
                    observed.conversationID.flatMap(UUID.init(uuidString:)) else { return nil }
            var value = observed
            value.session = live
            return value
        }
        // The graph can show continuity even when a delivery needs a fresh read.
        // Never feed retained IDs to groupOperationInput or the delivery path.
        let displayRows = (groupConnectionObservation?.sessions ?? []).compactMap { observed -> SessionGroupLiveSession? in
            guard let session = sessions[observed.id], session.phase != .ended,
                  !isBackgroundGroupSession(session) else { return nil }
            var row = observed
            row.session = session
            guard let home = row.providerHome, let indicator = codexConnectionIndicators[row.id],
                  indicator == CodexConnectionIndicator(row, home: home, id: indicator.id),
                  canRetainCodexConnection(row, home: home, id: indicator.id),
                  (row.conversationID.flatMap(UUID.init(uuidString:)) ?? row.lastConfirmedCodexID) == indicator.id
            else { row.lastConfirmedCodexID = nil; return row }
            row.lastConfirmedCodexID = indicator.id
            row.conversationID = nil
            return row
        }
        return Dictionary(uniqueKeysWithValues: group.members.map { member in
            let live = UUID(uuidString: member.conversationID) == nil ? nil : SessionGroupMatching.match(member, in: current)
            let terminal = member.runtimeID.flatMap { sessions[$0] }.flatMap { session -> AgentSession? in
                guard [.agy, .codex].contains(member.agent), session.agent == member.agent,
                      session.phase != .ended, session.cwd == member.cwd else { return nil }
                return session
            }
            let observedTerminal = live?.session ?? terminal
            let displayPhase = live.map { groupDisplayPhase($0.session, observation: $0) }
                ?? unverifiedTerminalPhase(member, observed: current)
                ?? observedTerminal.map { groupDisplayPhase($0, observation: nil) }
            let inbox = inboxes[member.id]
            let input = groupOperationInput(live, stopped: stopped, clearing: pendingClear(groupID: group.id, memberID: member.id) != nil)
            let retained = live == nil && SessionGroupMatching.showsLastConfirmedConversation(member, in: displayRows)
            let count = inbox?.unacknowledgedCount ?? 0
            let blocked: Bool
            if case .deferred = input { blocked = true } else { blocked = false }
            return (member.id, SessionGroupMemberOperation(
                phase: live == nil ? nil : displayPhase, input: input, unacknowledgedCount: count,
                lastAcknowledgedAt: inbox?.lastAcknowledgedAt, firstPendingAt: inbox?.firstPendingAt,
                lastDeliveryFailure: inbox?.lastDeliveryFailure,
                isDeliveryBlocked: count > 0 && (inbox?.hasParkedMessage == true ||
                    inbox?.hasNotificationHead == true && (blocked || inbox?.headDidNotStart == true)), terminalPhase: displayPhase,
                retainedConversationPhase: retained ? displayPhase : nil))
        })
    }

    func backgroundComposerReady(_ live: SessionGroupLiveSession) -> Bool {
        let frame = remoteFrames[live.id]?.frame
        let observed = remoteObservedScreens[live.id]
        let raw: String
        if let observed, observed.observedAt >= (frame?.observedAt ?? .distantPast), Date().timeIntervalSince(observed.observedAt) <= 10 {
            raw = observed.raw
        } else if let frame, frame.outputReason == nil, Date().timeIntervalSince(frame.observedAt) <= 10 {
            raw = frame.screen
        } else { return false }
        let agent = live.session.agent
        return (ActivityDetector.backgroundCount(raw,agent:agent) ?? 0) > 0 &&
            ActivityDetector.detect(raw,agent:agent).phase == .idle && Self.emptyGroupComposer(raw,agent:agent) &&
            !RemoteMessageReadiness.hasMenu(raw,agent:agent)
    }

    private func groupOperationInput(_ live: SessionGroupLiveSession?, stopped: Bool, clearing: Bool) -> SessionGroupMemberOperation.Input {
        if stopped { return .deferred("AutoApprove 일시 정지") }
        if clearing { return .deferred("그룹 세션 초기화 중") }
        guard let live else { return .unverified }
        let session = live.session
        if live.claudeRegisteredStatus == "shell" && !backgroundComposerReady(live) { return .deferred("Claude Code에서 셸 명령 실행 중") }
        if [.approval, .input].contains(session.phase) || session.pendingInTerminal || session.osPermissionWaiting == true {
            return .deferred("터미널에서 승인 또는 입력 대기")
        }
        if automaticInputBusy(session.id) || sendingMessages.contains(session.id) || userInputHasPriority(session.id) {
            return .deferred("다른 터미널 입력 진행 중")
        }
        if backgroundComposerReady(live), live.claudeRegisteredStatus.map(ClaudeSessionRegistration.acceptsPrompt) ?? true { return .idle }
        if session.phase == .working { return .deferred("세션 작업 중") }
        return session.phase == .idle ? .idle : .unverified
    }

    func saveGroupOrchestration(_ state: SessionGroupOrchestration) throws {
        let data = try JSONEncoder().encode(state)
        try store.set(SessionGroupOrchestration.storeKey, String(decoding: data, as: UTF8.self))
        let previous = Dictionary((groupOrchestrationCache?.assignments ?? []).map { ($0.id,$0.status) }, uniquingKeysWith: { _,new in new })
        if groupOrchestrationCache != state { groupDeliveryChanges.notify() }
        groupOrchestrationCache = state
        if let box = try? groupMailbox() {
            for item in state.assignments where previous[item.id] != item.status {
                try? box.taskEvent(item, kind: "task_" + item.status.rawValue)
            }
        }
        refreshGroupWaits()
        if !sessionGroupBadges.isEmpty { publish() }
    }

    @discardableResult
    public func restartSessions(_ ids: [String], resume: Bool = true) -> SessionRestartProgress {
        startSessionOperation(ids, operation: resume ? .resumeWork : .restart)
    }

    @discardableResult
    public func recoverMCPConnections(_ ids: [String], restartCLI: Bool = false) -> SessionRestartProgress {
        startSessionOperation(ids, operation: restartCLI ? .restartForMCP : .recoverMCP)
    }

    public func restartSessionApplyingSettings(_ id: String, settings: TerminalProfileExecutionSettings) throws {
        guard let session = sessions[id], [.claude, .agy].contains(session.agent),
              session.phase == .idle, !session.pendingInTerminal, sessionRestartTasks[id] == nil else {
            throw AppError.message("세션이 대기 상태가 되면 다시 적용해주세요.")
        }
        guard let host = ScreenHost(kind: session.terminal), screenConnections[host]?.enabled == true,
              screenAdapters[host]?.restart != nil else { throw AppError.message("같은 탭에서 재시작할 수 있는 터미널 연결이 필요합니다.") }
        _ = try TerminalProfileExecutionSettings(model: settings.model, reasoningEffort: settings.reasoningEffort).validated(agent: session.agent.rawValue)
        _ = startSessionOperation([id], operation: .restart, requestedSettings: settings)
    }

    private func startSessionOperation(_ ids: [String], operation: SessionRestartItem.Operation, requestedSettings: TerminalProfileExecutionSettings? = nil) -> SessionRestartProgress {
        let ids = Array(Set(ids)).sorted().filter { sessionRestartTasks[$0] == nil }
        let now = Date()
        guard !ids.isEmpty else { return snapshot.sessionRestart ?? SessionRestartProgress(items: [], startedAt: now) }
        var items = (snapshot.sessionRestart?.items ?? []).filter { !ids.contains($0.id) && (requestedSettings != nil || $0.phase == .done || !$0.phase.isFinished) }
        for id in ids {
            guard let session = sessions[id], session.phase != .ended, session.agent != .shell else { continue }
            items.append(SessionRestartItem(id: id, title: session.displayedTerminalTitle, phase: .waiting, message: "대화와 종료할 CLI를 확인하고 있습니다.", at: now))
            items[items.count - 1].operation = operation
            items[items.count - 1].requestedSettings = requestedSettings
            sessionRestartTasks[id] = Task { [weak self] in await self?.runSessionRestart(id, operation: operation, requestedSettings: requestedSettings) }
        }
        let progress = SessionRestartProgress(items: items, startedAt: now)
        snapshot.sessionRestart = progress
        return progress
    }

    /// Stops restarts that have not exited their CLI yet. A CLI that already exited still gets its resume command.
    public func cancelSessionRestarts() {
        for item in snapshot.sessionRestart?.items ?? [] where item.phase == .waiting {
            sessionRestartTasks[item.id]?.cancel()
            updateRestart(item.id, .cancelled, "다시 시작을 취소했습니다.")
        }
    }

    /// Retries only the sessions whose restart failed and whose original CLI is still running.
    public func retryFailedSessionRestarts() {
        let failed = snapshot.sessionRestart?.items.filter { $0.phase == .failed && sessions[$0.id]?.phase != .ended && sessions[$0.id] != nil }.map(\.id) ?? []
        guard !failed.isEmpty else { return }
        let rows = snapshot.sessionRestart?.items ?? []
        for item in rows where failed.contains(item.id) && item.requestedSettings != nil {
            _ = startSessionOperation([item.id], operation: .restart, requestedSettings: item.requestedSettings)
        }
        for (mode, items) in Dictionary(grouping: rows.filter { failed.contains($0.id) && !$0.isMCPRecovery && $0.requestedSettings == nil }, by: { $0.operation ?? .resumeWork }) {
            _ = startSessionOperation(items.map(\.id), operation: mode)
        }
    }

    public func dismissSessionRestarts() {
        guard snapshot.sessionRestart?.isActive != true else { return }
        snapshot.sessionRestart = nil
    }

    private func updateRestart(_ id: String, _ phase: SessionRestartItem.Phase, _ message: String, newSessionID: String? = nil) {
        guard var progress = snapshot.sessionRestart, let index = progress.items.firstIndex(where: { $0.id == id }),
              !progress.items[index].phase.isFinished else { return }
        progress.items[index].phase = phase; progress.items[index].message = message; progress.items[index].updatedAt = Date()
        if let newSessionID { progress.items[index].newSessionID = newSessionID }
        snapshot.sessionRestart = progress
    }

    private func codexMCPConnected(_ process: ProcessRecord, thread: String, home: String?) async -> Bool {
        guard let home else { return false }
        return await Task.detached(priority: .utility) {
            guard let verified = CodexServerLocation.connectedHome(pid: process.pid, hints: [home]),
                  let reply = try? CodexQueueConnection(home: verified).request("mcpServerStatus/list",
                    ["threadId": thread, "serverName": "autoapprove", "detail": "toolsAndAuthOnly"]),
                  let rows = reply["data"] as? [JSONObject] else { return false }
            return rows.contains { $0["name"] as? String == "autoapprove" && $0["runtimeStatus"] as? String == "connected" &&
                ($0["serverInfo"] as? JSONObject)?["name"] as? String == "autoapprove" }
        }.value
    }

    private func confirmedMCPInitialization(_ id: String, since start: Date) async -> Bool {
        let deadline = Date().addingTimeInterval(15)
        while !Task.isCancelled, Date() < deadline {
            if let seen = mcpInitializations[id], seen.at >= start { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    private func runSessionRestart(_ id: String, operation: SessionRestartItem.Operation, requestedSettings: TerminalProfileExecutionSettings?) async {
        let recovery = operation == .recoverMCP || operation == .restartForMCP
        let resume = operation == .resumeWork
        defer {
            restartTerminalOwners = restartTerminalOwners.filter { $0.value != id }
            if snapshot.sessionRestart?.items.contains(where: { $0.id == id && !$0.phase.isFinished }) == true {
                updateRestart(id, .cancelled, "재시작 처리가 중단되었습니다.")
            }
            sessionRestartTasks.removeValue(forKey: id)
        }
        func fail(_ message: String) { updateRestart(id, .failed, message) }
        guard let original = sessions[id] else { return fail("세션을 찾지 못했습니다.") }
        if operation == .recoverMCP && original.agent == .claude && ![.terminal, .iterm, .pty].contains(original.terminal) {
            let start = Date()
            updateRestart(id, .confirming, "Claude Code에서 AutoApprove MCP를 다시 연결하고 있습니다.")
            do {
                _ = try await sendOriginalTerminalMessage(original, object: ["text": "/mcp reconnect autoapprove", "revision": "mcp-recovery"], textOnly: true, backgroundOnly: true, callerConfirmsCommand: true) { frame in
                    guard let current = self.sessions[id], current.phase != .working, !current.pendingInTerminal,
                          ClaudeComposerReadiness.isEmpty(frame.screen),
                          let status = await self.claudeStatuses([current])[id], ClaudeSessionRegistration.acceptsPrompt(status),
                          !(await self.userInputHasPriority(id, backgroundOnly: true)) else {
                        throw AppError.message("Claude의 빈 입력창과 대기 상태를 확인한 후 다시 시도해주세요.")
                    }
                }
            } catch { return fail(error.localizedDescription) }
            if await confirmedMCPInitialization(id, since: start) {
                updateRestart(id, .done, "같은 Claude 세션에서 AutoApprove MCP 초기화를 확인했습니다.")
            } else { fail("AutoApprove MCP 초기화를 확인하지 못했습니다. 서버 등록 상태를 확인하거나 같은 대화로 다시 시작해주세요.") }
            return
        }
        guard let host = ScreenHost(kind: original.terminal), host == .terminal || host == .iterm || host == .pty,
              screenConnections[host]?.enabled == true, let adapter = screenAdapters[host], let restart = adapter.restart else {
            return fail("이 터미널(\(original.hostTitle))은 다시 시작 입력을 지원하지 않습니다. Terminal, iTerm2, AutoApprove PTY에서만 다시 시작합니다.")
        }
        func valid(_ value: String?) -> String? {
            if original.agent == .codex { return currentCodexID(id, value) == nil ? nil : value }
            return value.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        }
        let observed = try? await readSessionGroupSessions(runtimeID: id, reconcile: false).first
        if observed?.providerIdentityAmbiguous == true { return fail("원래 대화를 식별하지 못해 재시작을 중단했습니다.") }
        var conversation = valid(observed?.conversationID) ?? valid(original.agent != .codex
            ? original.providerID : questionThreadBySession[id] ?? original.codexApprovalBinding?.threadID)
        let scopedReader = terminalProcessReader
        @Sendable func reader() throws -> [ProcessRecord] { try scopedReader(original.tty, original.pid) }
        guard let records = try? await Task.detached(operation: { try reader() }).value,
              let process = records.first(where: { $0.key == id && $0.agent == original.agent && "/dev/" + $0.tty == original.tty }) else {
            return fail("CLI 프로세스를 확인하지 못했습니다.")
        }
        let chain = ProcessDiscovery.ancestors(of: process.parent, records: records)
        guard let index = chain.firstIndex(where: { $0.tty == process.tty && SessionExitRecovery.isShell($0) }),
              chain[..<index].allSatisfy({ $0.tty == process.tty }) else {
            let shellless = chain.first.map { $0.tty == process.tty && ($0.executable as NSString).lastPathComponent == "login" } == true
            return fail(shellless
                ? "셸 없이 실행된 세션이라 같은 탭에서 다시 열 수 없어 건드리지 않았습니다. 세션 프로필로 다시 복원하면 다음부터 같은 탭에서 다시 시작합니다."
                : "CLI를 실행한 셸을 확인하지 못해 다시 시작하지 않았습니다.")
        }
        let shell = chain[index]
        let argumentsReader = processArgumentsReader, pathReader = processPathReader
        var environment = await Task.detached {
            ProcessEnvironment.read(process, names: ProcessEnvironment.names.union(["PATH", "HOME"])) ?? [:]
        }.value
        let installed = SessionRestartCommand.installedLauncher(agent: original.agent, path: environment["PATH"],
            runningExecutable: process.executable, userHome: environment["HOME"])
        let executable: String
        if let installed { executable = installed }
        else if process.executable.hasPrefix("/") { executable = process.executable }
        else if let path = await Task.detached(operation: { pathReader(process) }).value { executable = path }
        else { return fail("CLI 실행 파일 경로를 확인하지 못했습니다.") }
        guard let argv = await Task.detached(operation: { argumentsReader(process) }).value, !argv.isEmpty else {
            return fail("CLI의 실행 옵션을 읽지 못했습니다.")
        }
        do { _ = try SessionRestartCommand.plan(agent: original.agent, executable: executable, argv: Array(argv.dropFirst()), conversationID: UUID().uuidString, requestedSettings: requestedSettings) }
        catch { return fail(error.localizedDescription) }

        guard !Task.isCancelled, !remoteInputStopped else { return }
        guard let current = sessions[id], current.phase != .ended else { return fail("다시 시작하기 전에 세션이 종료되었습니다.") }
        if conversation == nil, current.agent == .codex {
            updateRestart(id, .waiting, "터미널의 /status 화면에서 대화 ID를 확인하고 있습니다.")
            conversation = valid(try? await statusConversationID(current))
            if let conversation { groupStatusIdentities[id] = GroupStatusIdentity(session: current, conversationID: conversation, home: nil) }
        }
        var launchedConversation = false
        if !recovery, conversation == nil, current.phase == .idle {
            let tokens = Array(argv.dropFirst())
            let flags: Set<String> = current.agent == .claude ? ["--resume", "-r", "--session-id"] : ["resume"]
            if let index = tokens.firstIndex(where: { flags.contains($0) }), index + 1 < tokens.count, let id = valid(tokens[index + 1]) {
                conversation = id; launchedConversation = true
            }
        }
        guard let conversation else { return fail("대화 ID를 확인하지 못해 같은 대화로 다시 열 수 없습니다.") }
        let codexContext:CodexCLIContext?
        do {
            if original.agent == .codex, let installed {
                let source = environment
                codexContext = try await Task.detached(priority: .utility) {
                    let userHome = source["HOME"] ?? NSHomeDirectory()
                    let hint = try CodexAccountTransitionTarget.canonicalHome(source["CODEX_HOME"] ?? userHome + "/.codex")
                    let home = CodexServerLocation.connectedHome(pid: process.pid, hints: [hint]) ?? hint
                    var launch = ProcessInfo.processInfo.environment
                    launch["PATH"] = source["PATH"]
                    guard let cli = try CodexCLIContext.resolve(home: home, userHome: userHome, executable: installed, environment: launch) else {
                        throw AppError.message("현재 설치된 Codex 실행 파일을 열 수 없습니다.")
                    }
                    return try CodexOfficialExecutable.context(cli)
                }.value
            } else {
                codexContext = original.agent == .codex
                    ? try await Task.detached(priority: .utility) { try CodexOfficialExecutable.forSession(process) }.value : nil
            }
            try Task.checkCancellation()
        } catch is CancellationError {return}
        catch {return fail(error.localizedDescription)}
        let codexHome = codexContext.flatMap { CodexGroupIdentity.home(environment: $0.environment) }
        let home = codexHome ?? observed?.providerHome ?? TerminalProfileExecutionSettingsReader.home(for: original.agent, environment: environment)
        let live = SessionGroupLiveSession(session: original, conversationID: conversation, providerHome: home)
        let observedEffort = await sessionModelSettings([live])[id]?.reasoningEffort
        let currentSettings = try? TerminalProfileExecutionSettings(reasoningEffort: observedEffort).validated(agent: original.agent.rawValue)
        var plan: SessionRestartCommand.Plan
        do {
            plan = try SessionRestartCommand.plan(agent: original.agent, executable: codexContext?.executable ?? executable,
                argv: Array(argv.dropFirst()), conversationID: conversation, currentSettings: currentSettings ?? .init(), requestedSettings: requestedSettings)
        } catch { return fail(error.localizedDescription) }
        if original.agent == .claude {
            if recovery && !plan.arguments.contains("--strict-mcp-config") {
                updateRestart(id, .waiting, "현재 Claude 설정 홈의 AutoApprove MCP 등록을 확인합니다.")
                let repair = repairClaudeMCPRegistration, config = environment
                do { try await Task.detached { try repair(executable, original.cwd, config) }.value }
                catch { return fail(error.localizedDescription) }
            }
            if !plan.arguments.contains(ClaudePromptBridge.plugin.path) { plan.arguments += ["--plugin-dir", ClaudePromptBridge.plugin.path] }
            environment[ClaudePromptBridge.key] = ClaudePromptBridge.channel(paths).path
        }
        let slot = original.tty
        let settleUntil = Date().addingTimeInterval(12)
        while restartTerminalOwners[slot] != nil || restartInputInFlight(on:slot) {
            guard !Task.isCancelled, !remoteInputStopped else { return }
            guard Date() < settleUntil else { return fail("선택한 탭의 입력이 끝나지 않아 CLI를 종료하지 않았습니다.") }
            updateRestart(id, .waiting, "선택한 탭에서 전달 중인 입력이 끝나기를 기다립니다.")
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard !Task.isCancelled, !remoteInputStopped else {return}
        guard let current = sessions[id], current.phase != .ended, current.tty == slot,
              current.pid == original.pid, current.started == original.started else { return fail("다시 시작하기 전에 세션이 바뀌었습니다.") }
        restartTerminalOwners[slot] = id
        let wasAutomatic = current.automatic
        let command:String
        do {
            let quoted = try codexContext.map { try $0.terminalInvocation(Array(plan.arguments.dropFirst())).map(HookInstaller.quote).joined(separator:" ") }
                ?? plan.command(cwd:nil,environment:environment)
            command = SessionExitRecovery.commandLine(quoted, for: shell)
        }
        catch {return fail(error.localizedDescription)}
        if requestedSettings == nil, process.isForeground {
            let job = records.filter { $0.tty == process.tty && $0.processGroup == process.processGroup }.map(\.pid)
            let target = ScreenTarget(tty: original.tty, handle: original.screenHandle, jobPIDs: job, sourcePID: process.pid, sourceStarted: process.started)
            updateRestart(id, .waiting, "원래 CLI에 Esc로 중단을 요청하고 같은 대화로 다시 시작합니다.")
            do {
                let _: TerminalDelivery = try await adapter.dispatchKeyboardInput(host, admissionWait: 5) {
                    guard try reader().contains(where: { $0.key == id && $0.tty == process.tty && $0.isForeground }) else { return .agentMissing }
                    if host == .terminal && adapter.usesHostIPC {
                        return try TerminalDeviceInput.restartEscape(target: target, agent: original.agent)
                    }
                    guard let frame = try adapter.readForValidation([target]).screens.first(where: { $0.tty == target.tty }) else { return .agentMissing }
                    return try adapter.input(target, frame.contents, original.agent, .init(kind: .escape))
                }
            } catch is CancellationError {return}
            catch let error as AutomationIPC.InputNotStarted {return fail(error.localizedDescription + " 기존 CLI는 실행 중입니다.")}
            catch let error as AutomationIPC.Failure {return fail(error.localizedDescription + " 기존 CLI는 실행 중입니다.")}
            catch {
                guard !Task.isCancelled, !remoteInputStopped else {return}
            }
        }
        let terminate = processTerminator
        guard let fresh = try? await Task.detached(operation: { try reader() }).value,
              fresh.contains(where: { $0.pid == process.pid && $0.started == process.started && $0.agent == original.agent && $0.tty == process.tty }),
              fresh.contains(where: { $0.pid == shell.pid && $0.started == shell.started && $0.tty == shell.tty }) else {
            return fail("CLI나 셸이 바뀌어 종료하지 않았습니다.")
        }
        guard !Task.isCancelled, !remoteInputStopped else { return }
        guard fresh.contains(where: { $0.key == process.key && ProcessDiscovery.ancestors(of: $0.parent, records: fresh)
            .contains(where: { $0.key == shell.key }) }),
              restartTerminalOwners[slot] == id, !restartInputInFlight(on:slot) else {
            return fail("CLI와 셸의 연결 또는 입력 상태가 바뀌어 종료하지 않았습니다.")
        }
        if host == .terminal, nativeKeyboardActivity.frontmostBundle() == host.bundleID {
            let inputTargetTTY = nativeKeyboardActivity.inputTargetTTY
            let focusedTTY = await Task.detached(priority:.userInitiated) {inputTargetTTY(.terminal)}.value
            guard focusedTTY == original.tty else {return fail("다른 Terminal 탭을 사용 중이어서 원래 CLI를 유지했습니다. 대상 탭을 선택하거나 다른 앱으로 이동한 뒤 다시 시도해주세요.")}
        }
        if requestedSettings != nil {
            let target = ScreenTarget(tty: original.tty, handle: original.screenHandle,
                jobPIDs: records.filter { $0.tty == process.tty && $0.processGroup == process.processGroup }.map(\.pid),
                sourcePID: process.pid, sourceStarted: process.started)
            do {
                let screen = try await adapter.readForValidation([target], host: host).screens.first { $0.tty == target.tty }
                guard let contents = screen?.contents,
                      original.agent == .claude ? ClaudeComposerReadiness.isEmpty(contents) : AgyComposerReadiness.isEmpty(contents),
                      sessions[id]?.phase == .idle, sessions[id]?.pendingInTerminal == false else {
                    return fail("입력창이 비어 있고 세션이 대기 중일 때 다시 적용해주세요.")
                }
            } catch { return fail(error.localizedDescription) }
            guard !Task.isCancelled, !remoteInputStopped else { return }
        }
        let recoveryStarted = Date()
        updateRestart(id, .exiting, "선택한 CLI에 종료 신호를 보내고 있습니다.")
        guard log(AuditEvent(sessionID: id, summary: "세션 다시 시작", outcome: "CLI 종료 신호 전달", source: host.title, context: AuditContext(session: current), request: command)) else {
            return fail("승인 내역을 저장하지 못해 종료하지 않았습니다.")
        }
        guard await Task.detached(operation: { terminate(process) }).value else { return fail("CLI에 종료 신호를 보내지 못했습니다.") }
        let manual = " 터미널에서 직접 실행해주세요: \(command)"

        let context = SessionExitRecovery(session: current, process: process, shell: shell, conversationID: conversation)
        let target = ScreenTarget(tty: current.tty, handle: current.screenHandle, jobPIDs: [shell.pid], sourcePID: shell.pid, sourceStarted: shell.started)
        let until = Date().addingTimeInterval(45)
        var sent = false
        var reason = "원래 셸이 터미널의 포그라운드로 돌아오지 않았습니다."
        var lastReason = ""

        var firstShellCheck = true
        while !sent {
            guard Date() < until else { return fail(reason + manual) }
            if lastReason != reason {
                updateRestart(id, .exiting, reason + " 같은 탭을 다시 확인합니다.")
                lastReason = reason
            }
            guard !Task.isCancelled, !remoteInputStopped else { return }
            if !firstShellCheck { try? await Task.sleep(for: .milliseconds(Date().timeIntervalSince(recoveryStarted) < 2 ? 150 : 500)) }
            firstShellCheck = false
            guard let live = try? await Task.detached(operation: { try reader() }).value, context.verifiedShell(in: live) != nil else {
                reason = "원래 셸이 터미널의 포그라운드로 돌아오지 않았습니다."
                continue
            }
            let frame = try? await adapter.readForValidation([target], host: host)
            guard let prompt = frame?.screens.first(where: { $0.tty == target.tty })?.contents else {
                reason = "원래 탭의 화면을 읽지 못했습니다."
                continue
            }
            guard SessionExitRecovery.emptyShellPrompt(prompt) else {
                reason = "셸은 돌아왔지만 빈 프롬프트를 확인하지 못했습니다."
                continue
            }
            guard !Task.isCancelled, !remoteInputStopped else { return }
            updateRestart(id, .launching, "같은 터미널에서 같은 대화를 다시 열고 있습니다.")
            do {
                let delivery = try await adapter.restartInput(host) {
                    try codexContext?.verifyUnchanged()
                    guard try context.verifiedShell(in: reader()) != nil else { return .agentMissing }
                    return try restart(target,prompt,command)
                }
                sent = delivery == .sent
                if !sent {
                    reason = delivery == .screenChanged ? "입력 직전에 셸 화면이 바뀌었습니다." : "터미널이 원래 셸 입력 대상을 확인하지 못했습니다."
                    lastReason = ""
                }
            }
            catch let error as AutomationIPC.InputNotStarted {
                reason = error.localizedDescription
                continue
            }
            catch { return fail("다시 시작 명령을 입력하지 못했습니다: \(error.localizedDescription)." + manual) }
        }
        restartTerminalOwners.removeValue(forKey: slot)
        log(AuditEvent(sessionID: id, summary: "세션 다시 시작", outcome: "같은 대화 다시 열기 입력", source: host.title, context: AuditContext(session: current), request: command))

        // Find the new CLI on that terminal and carry the automatic approval choice over.
        updateRestart(id, .confirming, "새 CLI 실행을 확인하고 있습니다.")
        let confirmUntil = Date().addingTimeInterval(60)
        while Date() < confirmUntil, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard let live = try? await Task.detached(operation: { try reader() }).value else { continue }
            let index = ProcessDiscovery.index(live)
            let replacements = live.filter { candidate in
                candidate.agent == original.agent && candidate.tty == process.tty && candidate.key != id &&
                ProcessDiscovery.ancestors(of: candidate.parent, byPID: index).contains { $0.pid == shell.pid && $0.started == shell.started }
            }
            guard replacements.count == 1, let next = replacements.first, let replacement = sessions[next.key], replacement.phase != .ended else { continue }
            if wasAutomatic {
                try? store.set("automatic:\(next.key)", "true")
                sessions[next.key]?.automatic = true
            }
            if let slot = sessionOrder.firstIndex(of: id), !sessionOrder.contains(next.key) {
                sessionOrder[slot] = next.key
                if let json = try? JSONEncoder().encode(sessionOrder) { try? store.set("sessionOrder", String(decoding: json, as: UTF8.self)) }
            }
            refreshSessionGroupBadges()
            publish()
            let note = plan.dropped.isEmpty ? "" : " 다시 적용하지 않은 실행 인자: \(plan.dropped.joined(separator: " "))"
            let source = launchedConversation ? " 현재 대화 ID를 찾지 못해 처음 실행할 때의 대화 ID(\(conversation.prefix(8)))로 열었습니다." : ""
            if recovery {
                updateRestart(id, .confirming, "같은 대화에서 AutoApprove MCP 초기화를 기다립니다.", newSessionID: next.key)
                var ready = original.agent == .codex ? await codexMCPConnected(next, thread: conversation, home: codexHome) : false
                if !ready { ready = await confirmedMCPInitialization(next.key, since: recoveryStarted) }
                if !ready, original.agent == .codex { ready = await codexMCPConnected(next, thread: conversation, home: codexHome) }
                return updateRestart(id, ready ? .done : .failed, ready ? "같은 대화를 다시 열고 AutoApprove MCP 초기화를 확인했습니다." : "대화를 다시 열었지만 이 세션의 MCP 초기화를 확인하지 못했습니다. autoapprove 서버 등록과 클라이언트의 MCP 상태를 확인해주세요.", newSessionID: next.key)
            }
            var resumed = ""
            if resume {
                updateRestart(id, .confirming, "진행하던 작업을 이어가도록 입력하고 있습니다.", newSessionID: next.key)
                resumed = await resumeWorkAfterRestart(next.key, host: host)
                    ? " 진행하던 작업을 이어가도록 입력했습니다."
                    : " 진행하던 작업을 이어가라는 입력은 전달하지 못했습니다. 필요하면 터미널에서 직접 입력해주세요."
            }
            return updateRestart(id, .done, "같은 탭에서 같은 대화로 다시 시작했습니다." + resumed + source + note, newSessionID: next.key)
        }
        fail("다시 시작 명령은 입력했지만 새 CLI를 확인하지 못했습니다. 터미널을 확인해주세요.")
    }

    /// Types the resume line into a restarted session once its CLI accepts input. A dialog on the new screen
    /// (for example a choice about how to reopen a long conversation) is left for the user.
    private func resumeWorkAfterRestart(_ id: String, host: ScreenHost) async -> Bool {
        let until = Date().addingTimeInterval(restartResumeWait)
        var readySince: Date?
        while Date() < until, !Task.isCancelled, !remoteInputStopped {
            try? await Task.sleep(for: .milliseconds(500))
            guard let session = sessions[id], session.phase != .ended else { return false }
            var ready = session.phase == .idle
            if session.agent == .claude, let status = await claudeStatuses([session])[id] { ready = status == "idle" }
            if ready, session.pendingInTerminal || liveClaudeHooks.values.contains(where: { $0.request.sessionID == id }) { ready = false }
            guard ready else { readySince = nil; continue }
            // The registration appears before the input box does, so the idle state must hold for a moment.
            guard let since = readySince else { readySince = Date(); continue }
            guard Date().timeIntervalSince(since) >= restartResumeSettle else { continue }
            if let frame = try? await remoteTerminal(sessionID: id, realtime: true), frame.question != nil { return false }
            guard let current = sessions[id], current.phase != .ended else { return false }
            do { try await sendGroupLine(current, text: SessionRestartCommand.resumePrompt) } catch { return false }
            log(AuditEvent(sessionID: id, summary: "세션 다시 시작", outcome: "진행하던 작업 이어가기 입력", source: host.title,
                           context: AuditContext(session: current), request: SessionRestartCommand.resumePrompt))
            return true
        }
        return false
    }

    /// Recomputes which live sessions belong to saved groups. Reading conversation identities
    /// is too costly for every publication, so the result is cached until the next refresh.
    public func refreshSessionGroupBadges() {
        if groupBadgeTask != nil { groupBadgeRefreshPending = true; return }
        groupBadgeTask = Task { @MainActor [weak self] in
            repeat {
                guard let self, !Task.isCancelled else { return }
                self.groupBadgeRefreshPending = false
                let groups = (try? SessionGroupStore(directory: self.paths.directory).load()) ?? []
                var next: [String: SessionGroupBadge] = [:]
                let followTabs = self.pollTask != nil && !self.remoteInputStopped && !self.snapshot.paused
                if !groups.isEmpty || (followTabs && !self.codexDirectories.isEmpty),
                   let live = try? await self.sessionGroupSessions() {
                    let refreshed = (try? SessionGroupStore(directory: self.paths.directory).load()) ?? groups
                    next = SessionGroupBadge.badges(groups: refreshed, live: live)
                    if followTabs { self.scheduleTabConversationRecovery(live, groups: refreshed) }
                }
                guard !Task.isCancelled else { return }
                self.groupBadgeRefreshedAt = Date()
                if next != self.sessionGroupBadges { self.sessionGroupBadges = next; self.publish() }
                if !self.groupBadgeRefreshPending { self.groupBadgeTask = nil; return }
            } while true
        }
    }

    func projectSessionGroup(_ session: AgentSession) -> AgentSession {
        guard var badge = sessionGroupBadges[session.id] else {
            guard session.sessionGroup != nil else { return session }
            var value = session; value.sessionGroup = nil; return value
        }
        if groupOrchestrationCache == nil { _ = try? groupOrchestration() }
        if groupOrchestrationCache != nil {
            let task = groupTaskBadges[badge.groupID]?[badge.memberID]
            badge.task = task?.task
            badge.pendingReports = task?.pendingReports ?? 0
        }
        var value = session; value.sessionGroup = badge
        return value
    }

    /// A worker's first completion after its task becomes a report for the member that assigned it.
    func receiveGroupTurn(conversation: String, turn: String, prompt: String, response: String?) {
        guard let id = SessionGroupMessage.terminalMessageID(prompt) else { return }
        do {
            let box = try groupMailbox()
            guard try box.confirmedPrompt(id, conversation: conversation, prompt: prompt),
                  let request = try box.message(id), request.deliversBody else { return }
            let state = try groupOrchestration()
            var resumedTask: UUID?
            var receipts: [UUID] = []
            try box.transaction {
                guard try box.claimTurn(id, turn: turn) else { return }
                try box.confirmDelivery(request)
                try box.forgetCodexQueue(id)
                for item in try box.submittedTogether(with: request, prompt: prompt) {
                    guard try box.claimTurn(item.id, turn: turn) else { continue }
                    try box.confirmDelivery(item)
                    if response == nil { try box.notePromptReceipt(item.id) }
                }
                // An observed report or choice question counts as received, exactly like an ACK.
                if [.report, .choiceQuestion].contains(request.kind) { receipts.append(id) }
                let isReference = request.isReferencePrompt(prompt)
                let batch = isReference ? [] : try box.batchSources(request)
                for item in batch {
                    try box.confirmDelivery(item)
                    if [.report, .choiceQuestion].contains(item.kind) { receipts.append(item.id) }
                }
                if response == nil { try box.notePromptReceipt(id) }
                guard !isReference, let response, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !response.contains("\0") else { return }
                let resumed = try box.resumedWait(for: request)
                resumedTask = resumed?.decision == nil ? resumed?.task : nil
                let question: SessionGroupMessage
                if request.kind == .question, try box.canAutomaticallyAnswer(id) {
                    question = request
                } else if request.kind == .notice, let key = request.sourceKey, key.hasPrefix("followup:"),
                          let originalID = UUID(uuidString: String(key.dropFirst(9))),
                          let original = try box.unansweredQuestion(originalID, in: request.groupID),
                          original.recipientID == request.recipientID, original.senderID == request.senderID,
                          try box.canAutomaticallyAnswer(originalID) {
                    question = original
                } else if let upstream = resumed?.decision,
                          let original = try box.message(upstream), original.kind == .question,
                          original.groupID == request.groupID, original.recipientID == request.recipientID {
                    question = original
                } else { return }
                guard try box.message(sourceKey: "answer:" + question.id.uuidString) == nil else { return }
                _ = try box.answer(question.id, id: nil, group: question.groupID, sender: question.recipientID,
                                   recipient: question.senderID, text: response)
                try box.reconcileWaits(assignments: state.assignments, group: request.groupID)
            }
            if let resumedTask, let response,
               let assignment = state.assignments.first(where: { $0.id == resumedTask &&
                   $0.groupID == request.groupID && $0.workerMemberID == request.recipientID }) {
                noteGroupCompletion(assignment.workerSessionID, WorkCompletion(id: turn, summary: response),
                                    conversation: conversation, turn: turn, resumedTask: resumedTask)
            }
            if !receipts.isEmpty { try applyGroupMessageAcknowledgements(receipts) }
            refreshGroupWaits()
        } catch {
            // The provider retains the original response if the local store cannot commit it.
        }
    }

    func noteGroupCompletion(_ sessionID: String, _ completion: WorkCompletion,
                                     conversation: String? = nil, prompt: String? = nil, turn: String? = nil,
                                     resumedTask: UUID? = nil) {
        guard var state = try? groupOrchestration(),
              let task = state.assignments.last(where: { $0.workerSessionID == sessionID && $0.status == .working && (resumedTask == nil || $0.id == resumedTask) && $0.sentAt <= completion.date.addingTimeInterval(1) }),
              let box = try? groupMailbox() else { return }
        do {
            if let expected = task.workerConversationID {
                guard expected.lowercased() == conversation?.lowercased(), let turn,
                      completion.originalResponse != nil else { return }
                if resumedTask == task.id {
                    guard try !box.taskStillWaiting(task.id) else { return }
                } else {
                    guard let prompt, try box.confirmedPrompt(task.id, conversation: expected, prompt: prompt),
                          try !box.tracksTask(task.id), try box.claimTurn(task.id, turn: turn) else { return }
                }
            } else if try box.tracksTask(task.id) { return }
            guard state.complete(id: task.id, completion: completion, preserveOriginal: task.workerConversationID != nil) != nil else { return }
            try saveGroupOrchestration(state)
        } catch { return }
        scheduleGroupDelivery()
    }

    func scheduleGroupDelivery() {
        guard groupDeliveryTask == nil else { groupDeliveryChanges.notify(); return }
        let observation = groupDeliveryChanges.observe(initiallyPending: false)
        groupDeliveryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if await !self.deliverGroupReports() { self.groupDeliveryTask = nil; return }
                await observation.waitForChange(timeout: self.groupDeliveryInterval)
            }
        }
    }

    /// Persist reports and detected choice questions before notifying the parent. ACK completes delivery.
    private func deliverGroupReports() async -> Bool {
        guard (try? groupOrchestration())?.needsWatching == true else { return false }
        guard !remoteInputStopped else { return true }
        await dispatchQueuedGroupTasks()
        await recoverClaudeGroupCompletions()
        await watchGroupQuestions()
        guard let state = try? groupOrchestration() else { return false }
        if Date().timeIntervalSince(lastMissingReportCheck) >= 60 {
            lastMissingReportCheck = Date()
            if let groups = try? SessionGroupStore(directory: paths.directory).load(), let box = try? groupMailbox() {
                for task in state.assignments where task.status == .working && task.isDelivered && Date().timeIntervalSince(task.sentAt) >= 60 {
                    if let session = sessions[task.workerSessionID], session.phase == .idle, !session.pendingInTerminal,
                       let raw = remoteObservedScreens[session.id], Date().timeIntervalSince(raw.observedAt) < 15,
                       raw.observedAt > task.sentAt, Self.emptyGroupComposer(raw.raw, agent: session.agent) {
                        try? box.taskEvent(task, kind: "idleWithoutReport")
                    }
                }
                for task in state.assignments where task.status == .working && task.isDelivered && Date().timeIntervalSince(task.sentAt) >= 1800 {
                    let key = "missingReport:" + task.id.uuidString
                    let existing = try? box.message(sourceKey:key)
                    if let existing, existing.acknowledgedAt != nil || existing.text.contains("백그라운드 셸") ||
                        ![nil,"not_started"].contains(existing.lastResult) || (try? box.submittedAt(existing.id)) != nil { continue }
                    guard let group = groups.first(where: { $0.id == task.groupID }),
                          [task.parentMemberID, task.workerMemberID].allSatisfy({ id in group.members.contains { $0.id == id } }) else { continue }
                    var detail = ""
                    if let member = group.members.first(where:{ $0.id == task.workerMemberID }), member.agent == .claude,
                       let observed = try? await readSessionGroupSessions(runtimeID:task.workerSessionID,reconcile:false),
                       let live = SessionGroupMatching.match(member,in:observed), live.id == task.workerSessionID,
                       live.conversationID == task.workerConversationID {
                        _ = try? await refreshBackgroundJobs(live,group:group,member:member)
                        let frame = try? await remoteTerminal(sessionID:live.id,realtime:true,textOnly:true, requireFresh: true)
                        if let info = try? backgroundDetails(group:group.id,member:member.id,live:live,screen:frame.flatMap { $0.outputReason == nil ? $0.screen : nil }),
                           let count = info.count, count > 0 {
                            detail = " 백그라운드 셸 " + String(count) + "개 실행 중."
                            for job in info.jobs.prefix(3) {
                                let minutes = job.startedAt.map { String(max(0,Int(Date().timeIntervalSince($0)/60))) + "분째" } ?? "시작 시각 미확인"
                                detail += " " + job.command + " (" + minutes + ")."
                            }
                            if info.jobs.isEmpty { detail += " 명령과 시작 시각 미확인." }
                        }
                    }
                    guard let latest = try? groupOrchestration().current(groupID:group.id,workerMemberID:task.workerMemberID),
                          latest.id == task.id, latest.status == .working, latest.parentMemberID == task.parentMemberID else { continue }
                    if let existing {
                        if !detail.isEmpty { try? box.enrichPendingTaskNotice(existing.id,detail:detail) }
                        continue
                    }
                    if (try? box.enqueue(groupID: task.groupID, senderID: task.parentMemberID, recipientID: task.parentMemberID,
                        kind: .notice, text: "[AutoApprove 보고 확인] 배정 후 30분 동안 완료 보고가 없습니다. 작업 " + task.id.uuidString + "의 현재 상태를 확인해주세요." + detail, sourceKey: key)) != nil { scheduleGroupMailboxDelivery() }
                }
            }
        }
        guard let latest = try? groupOrchestration() else { return false }
        enqueueGroupReports(reports: latest.undelivered, questions: latest.undeliveredQuestions)
        return (try? groupOrchestration())?.needsWatching ?? false
    }

    private func enqueueGroupReports(reports: [SessionGroupAssignment], questions: [SessionGroupAssignment]) {
        let pending = reports.map { ($0, false, "report:" + $0.id.uuidString) } +
            questions.compactMap { item in item.questionSource.map { (item, true, $0) } }
        guard !pending.isEmpty else { return }
        let groups = try? SessionGroupStore(directory: paths.directory).load()
        let stored = try? groupMailbox().storedReportSources(pending.map { item, _, source in
            [source, item.groupID.uuidString, item.workerMemberID.uuidString, item.parentMemberID.uuidString]
        })
        for (item, isQuestion, source) in pending {
            do {
                let exists: Bool
                if let stored { exists = stored.contains(source) }
                else {
                    let row = try groupMailbox().message(sourceKey: source)
                    exists = row?.acknowledgedAt == nil && row?.groupID == item.groupID && row?.senderID == item.workerMemberID && row?.recipientID == item.parentMemberID
                }
                if exists {
                    if groupMailboxTask == nil { scheduleGroupMailboxDelivery() }
                    continue
                }
                guard let group = groups?.first(where: { $0.id == item.groupID }),
                      group.members.contains(where: { $0.id == item.workerMemberID }),
                      group.members.contains(where: { $0.id == item.parentMemberID }) else { throw AppError.message("보고의 원래 그룹과 구성원을 확인하지 못해 보관하고 있습니다.") }
                let body = (isQuestion ? nil : item.originalResponse) ?? SessionGroupOrchestration.report(for: isQuestion ? [] : [item], questions: isQuestion ? [item] : [], titles: Dictionary(group.members.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first }))
                let message = try groupMailbox().enqueue(groupID: group.id, senderID: item.workerMemberID, recipientID: item.parentMemberID,
                    kind: isQuestion ? .choiceQuestion : .report, text: body, sourceKey: source,
                    originalReport: !isQuestion && item.originalResponse != nil,
                    priority: isQuestion && item.question?.isPermission == true ? (item.permissionPriority ?? .urgent) : .normal,
                    category: isQuestion && item.question?.isPermission == true ? .permissionRequest : .message)
                let box = try groupMailbox()
                if try box.acknowledgedBatchContains(message) { try box.confirmDelivery(message) }
                if try box.message(message.id)?.acknowledgedAt != nil { try applyGroupMessageAcknowledgements([message.id]) }
                else { scheduleGroupMailboxDelivery() }
            } catch {
                if var latest = try? groupOrchestration(), latest.noteDeliveryFailure([item.id], error.localizedDescription) {
                    try? saveGroupOrchestration(latest)
                }
            }
        }
    }

    /// A missing Stop hook must not strand a delivered task forever. Only an
    /// idle, verified conversation's explicit final turn after this assignment
    /// can recover its report; an idle process alone is never completion proof.
    private func recoverClaudeGroupCompletions() async {
        guard let state = try? groupOrchestration() else { return }
        let working = state.assignments.filter {
            $0.status == .working && $0.isDelivered && sessions[$0.workerSessionID]?.agent == .claude && (try? groupMailbox().tracksTask($0.id)) == false
        }
        guard !working.isEmpty, let observed = try? await sessionGroupSessions(),
              let groups = try? SessionGroupStore(directory: paths.directory).load() else { return }
        let statuses = await claudeStatuses(observed.filter { live in working.contains { $0.workerSessionID == live.id } }.map(\.session))
        let reader = groupClaudeCompletionReader
        for item in working {
            guard !remoteInputStopped, !Task.isCancelled,
                  let member = groups.first(where: { $0.id == item.groupID })?.members.first(where: { $0.id == item.workerMemberID }),
                  let live = SessionGroupMatching.match(member, in: observed), live.id == item.workerSessionID,
                  statuses[live.id].map(ClaudeSessionRegistration.acceptsPrompt) == true, let current = sessions[live.id],
                  !current.pendingInTerminal, current.backgroundMonitoring != true,
                  current.interruption?.needsAttention != true,
                  ![.approval, .input, .ended].contains(current.phase),
                  let completion = await Task.detached(priority: .utility, operation: { reader(live, item.sentAt, item.task) }).value,
                  completion.date >= item.sentAt, completion.date <= Date().addingTimeInterval(5),
                  let latest = try? groupOrchestration().current(groupID: item.groupID, workerMemberID: item.workerMemberID),
                  latest.id == item.id, latest.status == .working else { continue }
            let evidence: String?
            if item.workerConversationID != nil, let promptAt = completion.originalPromptAt {
                evidence = try? groupMailbox().recoveryTurn(item.id, promptAt: promptAt, fallback: completion.id)
            } else {
                evidence = completion.id
            }
            noteGroupCompletion(item.workerSessionID, completion, conversation: live.conversationID,
                                prompt: SessionGroupOrchestration.taskMessage(item), turn: evidence)
        }
    }

    func applyGroupMessageAcknowledgements(_ ids: [UUID]) throws {
        var state = try groupOrchestration(), reports: [UUID] = [], questions: [UUID] = []
        for id in ids {
            guard let message = try groupMailbox().message(id), message.acknowledgedAt != nil, let source = message.sourceKey else { continue }
            let fields = source.split(separator: ":", maxSplits: 2).map(String.init)
            guard fields.count >= 2, let assignmentID = UUID(uuidString: fields[1]) else { continue }
            if message.kind == .report { reports.append(assignmentID) }
            if message.kind == .choiceQuestion, fields.count == 3,
               state.assignments.first(where: { $0.id == assignmentID })?.question?.id == fields[2] { questions.append(assignmentID) }
        }
        guard !reports.isEmpty || !questions.isEmpty else { return }
        state.markReported(reports); state.markQuestionsReported(questions); try saveGroupOrchestration(state)
    }

    /// The caller must be the target's direct parent in a group with a leader, and the target must be live.
    func verifyGroupDirection(_ groupID: UUID, caller: SessionGroupMember, target: SessionGroupMember, answeringCurrentTask: Bool = false) throws {
        let clear = pendingClear(groupID: groupID, memberID: target.id, runtime: target.runtimeID)
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }),
              group.members.contains(caller), group.members.contains(target), group.canDirect(caller.id, worker: target.id),
              clear == nil || (answeringCurrentTask && clear?.phase == "waiting") else {
            throw RemoteHTTPError(409, "구성원 연결 또는 지시 권한이 바뀌었습니다.", diagnostics: ["delivery": "not_started"])
        }
    }

    func directedGroupMembers(_ object: JSONObject, groupID: UUID, memberID: UUID, observed: [SessionGroupLiveSession]) async throws
        -> (SessionGroup, SessionGroupLiveSession, SessionGroupMember, SessionGroupMember) {
        let (caller, attribution) = try await sessionGroupCaller(object, observed: observed)
        guard let group = try SessionGroupStore(directory: paths.directory).load().first(where: { $0.id == groupID }) else {
            throw RemoteHTTPError(404, "그룹을 찾지 못했습니다. get_group_status로 현재 그룹을 확인해주세요.")
        }
        guard group.leaderMemberID != nil else { throw RemoteHTTPError(409, "이 그룹에는 그룹장이 없습니다. 관리 창의 세션 그룹에서 그룹장을 지정해주세요.") }
        guard let callerMember = group.members.first(where: { groupMemberIsCaller($0, in: group, caller: caller, observed: observed) }) else {
            throw RemoteHTTPError(403, "현재 세션은 이 그룹의 구성원으로 확인되지 않았습니다.")
        }
        guard let target = group.members.first(where: { $0.id == memberID }),
              !group.isLeader(memberID) || attribution != "provided_conversation_id", group.canDirect(callerMember.id, worker: memberID) else {
            throw RemoteHTTPError(403, "직속 하위 구성원에게만 지시하거나 답할 수 있습니다. get_group_status의 canAssign을 확인해주세요.")
        }
        return (group, caller, callerMember, target)
    }

    func groupDirectWorker(_ object: JSONObject, groupID: UUID, memberID: UUID) async throws
        -> (group: SessionGroup, caller: SessionGroupLiveSession, callerMember: SessionGroupMember,
            target: SessionGroupMember, worker: SessionGroupLiveSession, current: AgentSession) {
        let observed = try await sessionGroupSessions()
        let (group, caller, callerMember, target) = try await directedGroupMembers(object, groupID: groupID, memberID: memberID, observed: observed)
        guard let worker = SessionGroupMatching.match(target, in: observed), let current = sessions[worker.id] else {
            if let tool = object["tool"] as? String, ["assign_group_task", "replace_group_task"].contains(tool),
               let hold = assignmentHold(groupID: groupID, member: target, task: nil) { throw hold }
            throw RemoteHTTPError(409, "작업자 세션의 연결을 확인하지 못했습니다. get_session_groups의 canReconnect를 확인하고 reconnect_group_member로 재연결해주세요.")
        }
        return (group, caller, callerMember, target, worker, current)
    }

    func reportManualGroupPermission(_ session: AgentSession, screen: String) {
        guard !remoteInputStopped, !snapshot.paused, session.channel.isScreen,
              !effectiveAutomatic(session.id) || screens[session.id]?.isCurrent != true || groupDeletionHooks[session.id] != nil,
              let cached = groupOrchestrationCache else { return }
        let assignments = cached.assignments.filter {
            $0.workerSessionID == session.id && $0.status == .working && $0.isDelivered &&
                $0.sentAt <= (remoteObservedScreens[session.id]?.observedAt ?? .distantPast) && pendingClear(groupID: $0.groupID, memberID: $0.workerMemberID)?.phase != "issued"
        }
        let pending: [(UUID, GroupWorkerQuestion)] = assignments.compactMap { task in
            guard let question = delegablePermission(session, task: task, screen: screen),
                  savedReply("terminalChoice:\(session.id):\(question.terminalID)") == nil else { return nil }
            return (task.id, question)
        }
        let changed = recordGroupQuestions(pending, clearing: [])
        enqueueGroupReports(reports: [], questions: changed)
    }

    private func watchGroupQuestions() async {
        guard let initial = try? groupOrchestration() else { return }
        let working = initial.assignments.filter { $0.status == .working }
        groupQuestionSeen = groupQuestionSeen.filter { id, _ in working.contains { $0.id == id } }
        var noted: [(task: UUID, worker: String, request: String?, question: GroupWorkerQuestion)] = []
        var cleared: [(task: UUID, worker: String)] = []
        for item in working {
            guard let worker = sessions[item.workerSessionID], worker.phase == .input || worker.phase == .approval, !remoteInputStopped else {
                groupQuestionSeen[item.id] = nil
                if item.question != nil { cleared.append((item.id, item.workerSessionID)) }
                continue
            }
            guard let frame = try? await remoteTerminal(sessionID: worker.id, realtime: true) else { continue }
            guard let current = sessions[worker.id], current.phase == worker.phase,
                  current.pendingRequestID == worker.pendingRequestID else { continue }
            let permission = worker.phase == .approval
            guard !permission || item.isDelivered else { continue }
            let question = permission ? delegablePermission(current, task: item)
                : frame.question.flatMap { $0.reply == nil ? GroupWorkerQuestion(terminal: $0, permission: false) : nil }
            guard let question, savedReply("terminalChoice:\(worker.id):\(question.terminalID)") == nil,
                  !question.options.isEmpty else { continue }
            guard let seen = groupQuestionSeen[item.id], seen.id == question.id else {
                groupQuestionSeen[item.id] = (question.id, Date())
                continue
            }
            guard Date().timeIntervalSince(seen.since) >= groupQuestionGrace, item.question?.id != question.id else { continue }
            noted.append((item.id, worker.id, worker.pendingRequestID, question))
        }
        let current = noted.filter { item in
            guard let session = sessions[item.worker] else { return false }
            return session.pendingRequestID == item.request && session.phase == (item.question.isPermission ? .approval : .input)
        }
        let gone = cleared.filter { item in
            let phase = sessions[item.worker]?.phase
            return phase != .approval && phase != .input
        }
        _ = recordGroupQuestions(current.map { ($0.task, $0.question) }, clearing: gone.map(\.task))
    }

    private func recordGroupQuestions(_ noted: [(UUID, GroupWorkerQuestion)], clearing cleared: [UUID]) -> [SessionGroupAssignment] {
        guard !noted.isEmpty || !cleared.isEmpty, var state = try? groupOrchestration() else { return [] }
        cleared.forEach { state.clearQuestion($0) }
        var changed: [SessionGroupAssignment] = []
        for (id, question) in noted where state.noteQuestion(id, question) {
            if let item = state.assignments.first(where: { $0.id == id }) {
                changed.append(item)
                log(AuditEvent(sessionID: item.workerSessionID, summary: "세션 그룹 작업 \(item.shortID)",
                               outcome: question.isPermission ? "그룹장 위임 승인 요청 대기" : "그룹 작업 질문 보고 대기",
                               source: "세션 그룹", tool: "group_question", request: question.text))
            }
        }
        guard !changed.isEmpty || !cleared.isEmpty else { return [] }
        do { try saveGroupOrchestration(state); return changed }
        catch { return [] }
    }

    func delegablePermission(_ session: AgentSession, task: SessionGroupAssignment, screen: String? = nil) -> GroupWorkerQuestion? {
        guard !snapshot.paused, !hasOSPermissionWait(session.id), systemSafetyStates[session.id]?.notice.isPending != true,
              let raw = screen ?? remoteFrames[session.id]?.raw else { return nil }
        let prompt = PromptDetector.detect(raw, agent: session.agent)
        let screenRisk = prompt.flatMap { self.screenApprovalRisk($0, agent: session.agent, cwd: session.cwd) }
        let original = groupDeletionHooks[session.id]
        let risks = [session.systemCommandRisk, groupHookRisk[session.id], screenRisk].compactMap { $0 }
        guard let choice = TerminalChoiceQuestion.detectPermission(raw, agent: session.agent) else { return nil }
        if let original {
            guard let prompt, risks.allSatisfy({ $0 == original.risk }),
                  let review = GuardPaths.$current.withValue(sessionGuardPaths(session.cwd), operation: {
                      original.review(task: task, session: session, prompt: prompt, terminal: choice)
                  }) else { return nil }
            return GroupWorkerQuestion(terminal: choice, permission: true, deletionReview: review)
        }
        guard risks.isEmpty else { return nil }
        return GroupWorkerQuestion(terminal: choice, permission: true)
    }

    /// The status each Claude session registered for itself ("idle", "busy", "waiting", "shell", …).
    /// Sessions that are not Claude, or whose registration cannot be read, are left out.
    func claudeStatuses(_ targets: [AgentSession]) async -> [String: String] {
        let claude = targets.filter { $0.agent == .claude && $0.phase != .ended }
        guard !claude.isEmpty else { return [:] }
        // Delivery checks one or two recipients, several times a second while it confirms a submission;
        // reading those processes alone avoids a system-wide process snapshot on every check.
        let reader = processReader, single = singleProcessReader, registry = claudeRegistryReader
        return await Task.detached(priority: .utility) {
            let records: [ProcessRecord]?
            if claude.count <= 4 {
                records = try? claude.flatMap { try single($0.pid) }
            } else {
                records = try? reader()
            }
            guard let records else { return [:] }
            var result: [String: String] = [:]
            for session in claude {
                guard let record = records.first(where: { $0.key == session.id && $0.agent == .claude }) else { continue }
                let directory = ProcessEnvironment.read(record)?["CLAUDE_CONFIG_DIR"]
                let rows = directory.map { ClaudeSessionRegistry.read(records: [record], directory: URL(fileURLWithPath: $0)) } ?? registry([record])
                if let status = rows.first(where: { $0.processID == record.key })?.status { result[session.id] = status }
            }
            return result
        }.value
    }

    func managedClaudeComposerReady(channel: String, conversation: String?, screen: String) async throws -> Bool {
        let state = await ClaudePromptBridge.state(path: channel, paths: paths, conversation: conversation)
        switch state {
        case "draft":
            throw RemoteHTTPError(409, "Claude 입력창에 작성 중인 글이 있어 전달을 기다립니다.", diagnostics: ["delivery": "not_started"])
        case "empty": return ClaudeComposerReadiness.isEmpty(screen)
        case "suggestion": return ClaudeComposerReadiness.isEmpty(screen) || ClaudeComposerReadiness.framedCandidate(screen) != nil
        default:
            throw RemoteHTTPError(409, "Claude 입력창 상태 회신을 기다리고 있습니다.", diagnostics: ["delivery": "not_started"])
        }
    }

    private func submitRemainingClaudeDraft(_ text: String, session: AgentSession, live: SessionGroupLiveSession?,
                                           target: ScreenTarget, adapter: ScreenHostAdapter, messageID: UUID?, manualQuestion: Bool = false) async -> TerminalDelivery? {
        guard !text.isEmpty, !Task.isCancelled, !snapshot.paused, !remoteInputStopped,
              let host = ScreenHost(kind: session.terminal), let type = adapter.typeLine,
              let frame = try? await adapter.readForValidation([target], host: host).screens.first(where: { $0.tty == target.tty }),
              !RemoteMessageReadiness.hasMenu(frame.contents, agent: .claude) else { return nil }
        var matches = ClaudeComposerReadiness.containsOnly(text, screen: frame.contents)
        if let channel = live?.claudePromptChannel, adapter.checkedTypeLine != nil {
            matches = await ClaudeComposerReadiness.matchesBridgeDraft(text, visibleMatch: matches) { candidate in
                await ClaudePromptBridge.state(path: channel, paths: paths, conversation: live?.conversationID, expectedDraft: candidate)
            }
        }
        guard matches, let status = await claudeStatuses([session])[session.id], ClaudeSessionRegistration.acceptsPrompt(status),
              !(await userInputHasPriority(session.id, backgroundOnly: true)),
              !Task.isCancelled, !snapshot.paused, !remoteInputStopped,
              let current = sessions[session.id], current.phase != .ended, current.phase != .approval, !current.pendingInTerminal,
              !automaticInputBusy(session.id), current.tty == session.tty else { return nil }
        if let messageID, let conversation = live?.conversationID {
            guard (try? groupMailbox().claimSubmitEnter(messageID, conversation: conversation, prompt: text, manualQuestion: manualQuestion)) == true else { return nil }
        }
        do {
            let result = try await adapter.dispatchInput(host) {
                if let checked = adapter.checkedTypeLine { return try checked(target, "", frame.contents) }
                return try type(target, "")
            }
            if result == .screenChanged || result == .inputHeld, let messageID, let conversation = live?.conversationID {
                try groupMailbox().releaseSubmitEnter(messageID, conversation: conversation, prompt: text)
            }
            return result
        } catch is AutomationIPC.InputNotStarted {
            if let messageID, let conversation = live?.conversationID {
                do { try groupMailbox().releaseSubmitEnter(messageID, conversation: conversation, prompt: text) }
                catch { return .agentMissing }
            }
            return nil
        } catch { return .agentMissing }
    }

    func sendGroupLine(_ session: AgentSession, text: String, groupTarget: SessionGroupLiveSession? = nil, manualQuestion: Bool = false, preflight: (() async throws -> String?)? = nil) async throws {
        if session.agent == .agy {
            let conversation = groupTarget == nil ? session.providerID : groupTarget?.conversationID
            _ = try await sendOriginalTerminalMessage(session, object: ["text": text, "revision": "session-group"], textOnly: true, backgroundOnly: true) { frame in
                let locks = try? await Task.detached(priority: .utility) {
                    try ProcessOpenFiles.agyConversations(pid: session.pid, started: session.started)
                }.value
                let event = self.agyEvents[session.id]
                let expected = Set([conversation].compactMap { $0 })
                let verified = locks == expected || (locks == nil && conversation != nil && event?.conversationId == conversation)
                guard verified, conversation != nil || groupTarget?.id == session.id,
                      event.map({ $0.isIdle && $0.conversationId == conversation }) ?? true,
                      AgyComposerReadiness.isEmpty(frame.screen) else {
                    throw RemoteHTTPError(409, "agy의 현재 대화와 빈 입력창을 확인해주세요.", diagnostics: ["delivery":"not_started"])
                }
                _ = try await preflight?()
            }
            return
        }
        if session.agent == .claude, let host = ScreenHost(kind: session.terminal), screenConnections[host]?.enabled == true,
           let adapter = screenAdapters[host], let type = adapter.typeLine, let before = await claudeStatuses([session])[session.id] {
            guard ClaudeSessionRegistration.acceptsPrompt(before) else {
                throw RemoteHTTPError(409, "대상 Claude가 대기 상태가 아니어서 입력하지 않았습니다. (상태: \(before))", diagnostics: ["delivery": "not_started"])
            }
            let reader = singleProcessReader, pid = session.pid
            guard let records = try? await Task.detached(operation: { try reader(pid) }).value,
                  let process = records.first(where: { $0.key == session.id && $0.agent == .claude && "/dev/" + $0.tty == session.tty && $0.isForeground }),
                  sendingMessages.insert(session.id).inserted else {
                throw RemoteHTTPError(409, "대상 CLI를 확인하지 못해 입력하지 않았습니다.", diagnostics: ["delivery": "not_started"])
            }
            defer { sendingMessages.remove(session.id) }
            let target = ScreenTarget(tty: session.tty, handle: session.screenHandle, jobPIDs: [process.pid], sourcePID: process.pid, sourceStarted: process.started)
            let expected: String?
            do { expected = try await preflight?() }
            catch { throw Self.beforeTerminalWrite(error) }
            let delivered: TerminalDelivery
            do {
                delivered = try await adapter.dispatchInput(host) {
                    if let expected, let checked = adapter.checkedTypeLine { return try checked(target, text, expected) }
                    return try type(target, text)
                }
            } catch let error as AutomationIPC.InputNotStarted {
                throw RemoteHTTPError(409,error.localizedDescription,diagnostics:["delivery":"not_started","retryable":"true"])
            }
            let failure: String?
            switch delivered {
            case .sent: failure = nil
            case .missingTarget: failure = "대상 터미널 탭을 찾지 못해 입력하지 않았습니다."
            case .agentMissing: failure = "대상 탭의 CLI 프로세스를 확인하지 못해 입력하지 않았습니다."
            case .screenChanged: failure = "대상 탭의 화면이 바뀌어 입력하지 않았습니다."
            case .inputHeld: failure = "사용 중인 터미널의 포커스를 유지하기 위해 대상 탭 입력을 보류했습니다."
            }
            if let failure {
                throw RemoteHTTPError(409, failure, diagnostics: ["delivery": "not_started", "terminalResult": delivered.rawValue])
            }
            func submitted(within seconds: Double) async -> Bool {
                let until = Date().addingTimeInterval(seconds)
                while Date() < until {
                    try? await Task.sleep(for: .milliseconds(300))
                    if let status = await claudeStatuses([session])[session.id], !ClaudeSessionRegistration.acceptsPrompt(status) { return true }
                }
                return false
            }
            if await submitted(within: 1.5) { return }
            if let adapter = screenAdapters[host] {
                let deadline = Date().addingTimeInterval(3)
                repeat {
                    guard !Task.isCancelled, sessions[session.id]?.pendingInTerminal == false, !remoteInputStopped, !snapshot.paused else { break }
                    let result = await submitRemainingClaudeDraft(text, session: session, live: groupTarget, target: target,
                        adapter: adapter, messageID: SessionGroupMessage.terminalMessageID(text), manualQuestion: manualQuestion)
                    if let result, result != .screenChanged, result != .inputHeld { break }
                    if await submitted(within: 0.3) { return }
                } while Date() < deadline
            }
            if await submitted(within: 4) { return }
            throw RemoteHTTPError(409, "터미널에 입력했지만 제출을 확인하지 못했습니다. 대상 터미널의 입력창을 확인해주세요.", diagnostics: ["delivery": "unknown"])
        }
        _ = try await sendOriginalTerminalMessage(session, object: ["text": text, "revision": "session-group"], textOnly: true, backgroundOnly: true, preflight: { _ in
            _ = try await preflight?()
        })
    }

    /// Turns on automatic approval for a group worker. The global pause stays
    /// the user's decision and is reported rather than overridden.
    func enableGroupWorkerApproval(_ id: String) -> GroupWorkerApproval {
        var changed = false
        if sessions[id]?.automatic != true {
            do { try setAutomatic(id, enabled: true); changed = true } catch { return .unavailable }
        }
        if snapshot.paused { return changed ? .enabledWhilePaused : .paused }
        return changed ? .enabled : .already
    }

    func groupTaskJSON(_ assignment: SessionGroupAssignment?) -> Any {
        guard let assignment else { return NSNull() }
        let formatter = InternetTimestamp.shared
        return ["id": assignment.id.uuidString, "status": assignment.status.rawValue, "task": assignment.task,
                "sentAt": formatter.string(from: assignment.sentAt), "delivered": assignment.isDelivered,
                "completedAt": assignment.completedAt.map(formatter.string(from:)) as Any? ?? NSNull(),
                "summary": assignment.summary as Any? ?? NSNull(),
                "question": assignment.question.map { question -> JSONObject in
                    ["questionID": question.id, "permission": question.isPermission, "text": question.text, "options": question.options,
                     "seenAt": formatter.string(from: question.seenAt)]
                } as Any? ?? NSNull(),
                "interruptRequested": assignment.interruptCheckpoint != nil, "workScope": assignment.workScope as Any? ?? NSNull(),
                "deliveryError": assignment.deliveryError as Any? ?? NSNull()] as JSONObject
    }
}
