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

    private func canFollowTab(_ row: SessionGroupLiveSession, live: [SessionGroupLiveSession], groups: [SessionGroup],
                              explicitReview: Bool = false) -> Bool {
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
            guard owners.count == 1, let member = owners.first,
                  member.providerHome == nil || member.providerHome == home,
                  member.tabShell?.identifies(row.tabShell) != false,
                  SessionGroupMatching.connection(member, in: live)?.id == row.id,
                  SessionGroupMatching.permitsIdentityRefresh(member, candidate: row, conversation: nil, live: live),
                  pendingClear(groupID: group.id, memberID: member.id, runtime: row.id) == nil else { return false }
            let clear = latestMemberClear(groupID: group.id, memberID: member.id)?.target
            if clear?.awaitingModelReview == true { return false }
            // A legacy selection cannot be replaced by a passive read. Do not keep
            // opening a modal for a decision that requires the local switch.
            if !explicitReview, let binding = session.codexApprovalBinding, binding.discovered != true,
               let saved = codexDirectories[row.id], saved.retired, clear?.unconfirmedPreviousID == saved.id {
                return false
            }
            assigned = true
        }
        return assigned || (session.automatic && codexDirectories[row.id] != nil)
    }

    /// Failed writes keep their assignment barrier. Only a local enable request
    /// can use a fresh, owned status reply to recheck the still-running tab.
    struct RecheckedTab {
        let row: SessionGroupLiveSession
        let clears: [SessionGroupClearOperation]
    }

    func recheckReviewedTab(_ original: AgentSession, saved: CodexSessionDirectory) async throws -> RecheckedTab? {
        let runtime = original.id, epoch = observationEpoch, revision = automaticPreferenceRevision[runtime]
        let groups = SessionGroupStore(directory: paths.directory)
        guard saved.retired, let tab = saved.tab, let old = original.codexApprovalBinding, old.discovered != false,
              let bound = UUID(uuidString: old.threadID), store.value("codexApprovalBinding:" + runtime) != "",
              let job = try loadGroupClears().last(where: { $0.targets.contains { $0.runtimeID == runtime } }),
              let target = job.targets.first(where: { $0.runtimeID == runtime }),
              target.identifies(original), target.providerHome == saved.home, target.unconfirmedPreviousID == saved.id,
              let issued = target.issuedAt, issued < Date(),
              let group = try groups.load().first(where: { $0.id == job.groupID }),
              let member = group.members.first(where: { $0.id == target.memberID }),
              member.runtimeID == runtime, member.tabShell?.terminalSessionID == tab,
              UUID(uuidString: member.conversationID) == saved.id, member.providerHome == saved.home else { return nil }

        func currentTab(_ live: [SessionGroupLiveSession], groups: [SessionGroup]) -> SessionGroupLiveSession? {
            guard !Task.isCancelled, epoch == observationEpoch, revision == automaticPreferenceRevision[runtime],
                  codexDirectories[runtime] == saved, profileClearOrigins[runtime] == nil,
                  let row = live.first(where: { $0.id == runtime }), target.identifies(row.session),
                  row.session.cwd == original.cwd, row.providerHome == saved.home, row.tabShell?.terminalSessionID == tab,
                  row.session.codexApprovalBinding?.threadID == old.threadID, row.session.codexApprovalBinding?.discovered == old.discovered,
                  store.value("codexApprovalBinding:" + runtime) != "",
                  groups.first(where: { $0.id == job.groupID })?.members.first(where: { $0.id == member.id }) == member,
                  let latest = latestMemberClear(groupID: group.id, memberID: member.id),
                  latest.job.id == job.id, latest.target == target,
                  canFollowTab(row, live: live, groups: groups, explicitReview: true) else { return nil }
            return row
        }

        let before = try await readSessionGroupSessions(reconcile: false, useStatusCache: false,
                                                        priority: .userInitiated, shareMetadata: false)
        guard await !userInputHasPriority(runtime, backgroundOnly: true),
              let first = currentTab(before, groups: try groups.load()) else { return nil }
        let started = Date()
        let value = try await statusConversationID(first.session, backgroundOnly: true, requireIdle: true, forGroupClear: true)
        try Task.checkCancellation()
        guard let id = UUID(uuidString: value) else { return nil }
        let makeReader = codexDirectoryReader
        let proof = await Task.detached(priority: .userInitiated) { () -> CodexSessionDirectory? in
            let reader = makeReader()
            guard let directory = reader.resolve(first.session, home: saved.home, tab: tab, observed: id, saved: nil, resume: nil),
                  let inventory = try? reader.loaded(saved.home) else { return nil }
            let loaded = Set(inventory.compactMap(UUID.init(uuidString:)))
            guard loaded.contains(id), bound == id || !loaded.contains(bound) else { return nil }
            return directory
        }.value
        guard let proof else { return nil }
        let checked = try await readSessionGroupSessions(reconcile: false, useStatusCache: false,
                                                         priority: .userInitiated, shareMetadata: false)
        let latest = try groups.load()
        guard var last = currentTab(checked, groups: latest), last.tabShell == first.tabShell,
              last.session.terminalTitle == first.session.terminalTitle,
              (groupConversationStarts[runtime]?.since ?? .distantPast) <= started,
              SessionGroupMatching.permitsIdentityRefresh(member, candidate: last, conversation: id, live: checked),
              !latest.contains(where: { group in group.members.contains {
                  $0.agent == .codex && $0.providerHome == saved.home && UUID(uuidString: $0.conversationID) == id &&
                      !SessionGroupMatching.ownsTerminal($0, last)
              } }) else { return nil }
        var jobs = try loadGroupClears()
        guard let ji = jobs.lastIndex(where: { $0.targets.contains { $0.runtimeID == runtime } }),
              jobs[ji].id == job.id, let ti = jobs[ji].targets.firstIndex(of: target) else { return nil }
        if id == saved.id {
            // Retries have separate request IDs. Each matching attempt would
            // otherwise independently exclude this UUID from diagnostics.
            for index in jobs.indices where jobs[index].groupID == job.groupID {
                guard let slot = jobs[index].targets.firstIndex(where: { $0.memberID == member.id }) else { continue }
                let earlier = jobs[index].targets[slot]
                guard earlier.identifies(last.session), earlier.providerHome == saved.home,
                      earlier.unconfirmedPreviousID == id, let sent = earlier.issuedAt, sent < started else { continue }
                jobs[index].targets[slot].reconfirmedBeforeAt = started
            }
            jobs[ji].targets[ti].detail = "현재 탭에서 기존 대화 ID를 다시 확인했습니다. 초기화는 완료되지 않았습니다."
        }
        last.conversationID = id.uuidString.lowercased()
        last.codexDirectory = proof
        return RecheckedTab(row: last, clears: jobs)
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
