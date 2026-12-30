import Foundation

/// A live process can go idle for hours. Activity, titles and poll times are
/// not part of its identity. Keep only what is needed to compare two reads.
struct CodexConnectionIndicator: Equatable {
    let pid: Int32
    let started, tty, cwd, home: String
    let terminal: TerminalKind
    let tab: SessionGroupTabShell?
    let binding: String?
    let id: UUID

    init(_ row: SessionGroupLiveSession, home: String, id: UUID) {
        let session = row.session
        pid = session.pid
        started = session.started
        tty = session.tty
        cwd = session.cwd
        terminal = session.terminal
        tab = row.tabShell
        binding = session.codexApprovalBinding?.threadID.lowercased()
        self.home = home
        self.id = id
    }
}

extension ApprovalEngine {
    func canRetainCodexConnection(_ row: SessionGroupLiveSession, home: String, id: UUID) -> Bool {
        guard row.session.agent == .codex, row.session.phase != .ended, !row.providerIdentityAmbiguous,
              !isRetiredCodexConversation(row.id, id: id),
              profileClearOrigins[row.id].flatMap({ UUID(uuidString: $0.id) }) != id else { return false }
        let now = groupMCPClock()
        if groupMCPIdentities.values.contains(where: {
            $0.runtimeID == row.id && now - $0.observedAt < Self.groupMCPIdentityLifetime &&
            ($0.home != home || $0.conversationID != id)
        }) { return false }
        return !(groupClearOperations ?? []).contains { job in
            job.targets.contains { target in
                (target.issuedAt != nil || target.verifiedAt != nil) && target.identifies(row.session) &&
                target.providerHome == home && (UUID(uuidString: target.beforeID) == id || UUID(uuidString: target.savedID) == id)
            }
        }
    }

    /// Called after process revalidation. Only a unique ID observed during
    /// this run establishes continuity. A directory on disk cannot establish it.
    func updateCodexConnectionIndicator(_ row: inout SessionGroupLiveSession, excluding: Set<UUID> = []) {
        let session = row.session
        guard session.agent == .codex else { return }
        row.lastConfirmedCodexID = nil
        let previous = codexConnectionIndicators.removeValue(forKey: row.id)
        let observed = row.conversationID.flatMap(UUID.init(uuidString:))
        guard session.pid > 0, !session.started.isEmpty, let home = row.providerHome,
              let id = observed ?? previous?.id, !excluding.contains(id),
              canRetainCodexConnection(row, home: home, id: id) else { return }

        let indicator = CodexConnectionIndicator(row, home: home, id: id)
        if observed == nil {
            guard row.conversationID == nil, previous == indicator else { return }
            row.lastConfirmedCodexID = id
        }
        codexConnectionIndicators[row.id] = indicator
    }
}
