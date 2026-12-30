import Foundation

extension ApprovalEngine {
    /// Run separately from mailbox submission. Only a background-capable tab
    /// with an existing owner can be queried, even after its old ID was retired.
    func scheduleTabConversationRecovery(_ live: [SessionGroupLiveSession], groups: [SessionGroup]) {
        guard tabConversationTask == nil, !remoteInputStopped, !snapshot.paused else { return }
        let now = Date(), epoch = observationEpoch
        tabConversationRetryAfter = tabConversationRetryAfter.filter { $0.value > now && sessions[$0.key]?.phase != .ended }
        let candidates = live.filter {
            tabConversationRetryAfter[$0.id] == nil && canFollowTab($0, live: live, groups: groups)
        }
        guard !candidates.isEmpty else { return }
        tabConversationTask = Task { @MainActor [weak self] in
            defer { if self?.observationEpoch == epoch { self?.tabConversationTask = nil } }
            for row in candidates {
                guard let self, !Task.isCancelled, self.observationEpoch == epoch else { return }
                // A preceding tab in this batch may just have updated the same group.
                guard let latest = try? SessionGroupStore(directory: self.paths.directory).load() else { return }
                // A failed or interrupted read leaves the old mapping and queue intact.
                self.tabConversationRetryAfter[row.id] = Date().addingTimeInterval(30)
                try? await self.followTabConversation(row, groups: latest)
            }
        }
    }

    private func canFollowTab(_ row: SessionGroupLiveSession, live: [SessionGroupLiveSession], groups: [SessionGroup]) -> Bool {
        let session = row.session
        guard !remoteInputStopped, !snapshot.paused, session.agent == .codex, session.terminal == .terminal,
              row.conversationID == nil, !row.providerIdentityAmbiguous, let home = row.providerHome,
              [.idle, .unknown].contains(session.phase), !session.pendingInTerminal, session.pendingRequestID == nil,
              hasBackgroundStatusInput(session), screenAdapters[.terminal]?.backgroundInput != nil,
              canReadTabConversation(row.id), !automaticInputBusy(row.id), !codexAccountInputHeld(row.id),
              !isBackgroundGroupSession(session), remoteCanRead(session) else { return false }
        if let prior = codexDirectories[row.id], !prior.matches(session, home: home, tab: row.tabShell?.terminalSessionID) {
            return false
        }
        var assigned = false
        for group in groups {
            let owners = group.members.filter { SessionGroupMatching.ownsTerminal($0, row) }
            guard !owners.isEmpty else { continue }
            guard owners.count == 1, let member = owners.first, !groupClearActive(group.id),
                  member.providerHome == nil || member.providerHome == home,
                  member.tabShell?.identifies(row.tabShell) != false,
                  SessionGroupMatching.connection(member, in: live)?.id == row.id,
                  SessionGroupMatching.permitsIdentityRefresh(member, candidate: row, conversation: nil, live: live),
                  pendingClear(groupID: group.id, memberID: member.id) == nil,
                  latestMemberClear(groupID: group.id, memberID: member.id)?.target.awaitingModelReview != true else { return false }
            assigned = true
        }
        return assigned || (session.automatic && codexDirectories[row.id] != nil)
    }

    /// Read the original terminal twice around a fresh, owned status lookup.
    /// A displayed last-known UUID, launch command or tab name cannot satisfy this check.
    func followTabConversation(_ original: SessionGroupLiveSession, groups: [SessionGroup]) async throws {
        let runtime = original.id, epoch = observationEpoch
        let store = SessionGroupStore(directory: paths.directory)
        let previous = codexDirectories[runtime]
        guard let home = original.providerHome, !Task.isCancelled,
              await !userInputHasPriority(runtime, backgroundOnly: true) else { return }
        let before = try await sessionGroupSessions()
        guard let row = before.first(where: { $0.id == runtime }),
              row.providerHome == home, row.tabShell == original.tabShell,
              row.session.tty == original.session.tty, row.session.started == original.session.started,
              row.session.pid == original.session.pid, row.session.cwd == original.session.cwd,
              canFollowTab(row, live: before, groups: groups), try store.load() == groups,
              epoch == observationEpoch, !Task.isCancelled else { return }
        let started = Date()
        let value = try await statusConversationID(row.session, backgroundOnly: true, requireIdle: true)
        try Task.checkCancellation()
        guard let id = UUID(uuidString: value), !isRetiredCodexConversation(runtime, id: id) else { return }
        let checked = try await readSessionGroupSessions(reconcile: false, useStatusCache: false)
        try Task.checkCancellation()
        guard epoch == observationEpoch, try store.load() == groups,
              let last = checked.first(where: { $0.id == runtime }), last.tabShell == row.tabShell,
              last.providerHome == home, last.session.pid == row.session.pid, last.session.started == row.session.started,
              last.session.tty == row.session.tty, last.session.cwd == row.session.cwd,
              last.session.codexApprovalBinding?.threadID == row.session.codexApprovalBinding?.threadID,
              (profileClearOrigins[runtime]?.at ?? .distantPast) <= started,
              (groupConversationStarts[runtime]?.since ?? .distantPast) <= started,
              canRetainCodexConnection(last, home: home, id: id),
              !checked.contains(where: { $0.id != runtime && $0.session.agent == .codex && $0.providerHome == home &&
                  $0.conversationID.flatMap(UUID.init(uuidString:)) == id }),
              !groups.contains(where: { group in group.members.contains { member in
                  member.agent == .codex && member.providerHome == home && UUID(uuidString: member.conversationID) == id &&
                  !SessionGroupMatching.ownsTerminal(member, last)
              } }) else { return }
        if last.conversationID == nil {
            guard canFollowTab(last, live: checked, groups: groups), codexDirectories[runtime] == previous else { return }
            let name = CodexProfileConversationBinding.terminalName(last.session.terminalTitle, cwd: last.session.cwd)
            if let prior = CodexProfileConversationBinding.terminalName(row.session.terminalTitle, cwd: row.session.cwd),
               let name, prior != name { return }
            rememberTabConversation(last, id: id, home: home, name: name)
        } else if last.conversationID.flatMap(UUID.init(uuidString:)) != id { return }

        // Let normal reconciliation update groups, profiles and the process
        // directory, preserving assignments and already-submitted receipts.
        guard let resolved = try await sessionGroupSessions().first(where: { $0.id == runtime }),
              resolved.tabShell == row.tabShell, resolved.providerHome == home,
              resolved.conversationID.flatMap(UUID.init(uuidString:)) == id else { return }
        tabConversationRetryAfter.removeValue(forKey: runtime)
        mailboxIdentityRetryAfter.removeValue(forKey: runtime)
        wakeGroupMailbox(runtime)
        groupDeliveryChanges.notify()
        refreshSessionGroupBadges()
    }
}
