import Foundation
import Darwin

extension ApprovalEngine {
    /// Use the first real process inventory rather than spawning ps during startup.
    /// Preserve unfinished dispatch receipts and original shells that can still recover.
    func pruneRestoredCodexHomes(_ records: [ProcessRecord]) {
        let homes = Set(codexSessionAttachments.values.map(\.home)).union(codexAccountTransitionStates.keys)
        let missing = homes.filter { home in
            guard home.hasPrefix("/"), !home.utf8.contains(0), RemoteDiagnostics.isTemporaryHome(home) else { return false }
            let path = URL(fileURLWithPath: home).standardizedFileURL.resolvingSymlinksInPath().path
            var info = stat()
            guard lstat(path, &info) == -1 else { return false }
            return errno == ENOENT || errno == ENOTDIR
        }
        guard !missing.isEmpty else { return }
        let live = Set(records.map(\.key))
        codexSessionAttachments = codexSessionAttachments.filter { _, plan in
            !missing.contains(plan.home) || live.contains(plan.context.session.id) || live.contains(plan.context.shell.key) ||
                ![.ready, .review, .connected].contains(plan.phase) || plan.goalBeforePause != nil ||
                plan.pausedGoal != nil || plan.stoppedThread != nil || plan.continuationLoginRequestID != nil ||
                plan.toolHostShutdownWitnesses?.isEmpty == false
        }
        let recoverable = Set(codexSessionAttachments.values.map(\.home))
        codexAccountTransitionStates = codexAccountTransitionStates.filter { home, state in
            !missing.contains(home) || recoverable.contains(home) || state.witnesses.contains { witness in
                records.contains { $0.pid == witness.pid && $0.started == witness.started && "/dev/" + $0.tty == witness.tty }
            } || state.held && (state.restartReserved || !state.threads.isEmpty || !state.reservations.isEmpty ||
                state.resumeReservations?.isEmpty == false || state.continuationHolds?.isEmpty == false)
        }
    }

    func collectGroupMetadata(_ inputs: [(AgentSession, ProcessRecord)], agySnapshot: [String: AgyState], priority: TaskPriority,
                              environments: [Int32: [String: String]]? = nil,
                              shared: Bool = false, inventory: [Int32: ProcessRecord]? = nil) async throws -> [(SessionGroupLiveSession, [String: String]?)] {
        guard !inputs.isEmpty else { return [] }
        let epoch = observationEpoch, codexEnvironment = codexGroupEnvironment
        // Selected agent rows omit the shell. Use the complete inventory for
        // tab ownership even when a caller requests just one conversation.
        let byPID = inventory ?? ProcessDiscovery.index(records)
        let prepared = await Task.detached(priority: priority) {
            SessionMetadataInput.prepare(inputs, environments: environments, codexEnvironment: codexEnvironment)
        }.value
        try Task.checkCancellation()
        guard epoch == observationEpoch else { throw CancellationError() }
        let rows: SessionMetadataObservations.Rows
        if shared && !remoteInputStopped {
            let clearTargets = (groupClearOperations ?? []).flatMap(\.targets)
            rows = try await metadataObservations.read(prepared, key: { input in
                let session = input.session, id = session.id
                return .init(process: input.process, parent: byPID[input.process.parent], terminal: session.terminal, cwd: session.cwd,
                             title: session.terminalTitle, environment: input.environment, server: input.server,
                             binding: session.codexApprovalBinding?.threadID, saved: codexDirectories[id],
                             excluded: invalidatedGroupConversationIDs[id] ?? [],
                             mcp: session.agent == .codex ? groupMCPIdentity(for: session, home: input.server?.home)?.conversationID : nil,
                             clearTarget: clearTargets.last { $0.identifies(session) },
                             transition: input.server.flatMap { codexAccountTransitionStates[$0.home] },
                             hook: agySnapshot[id]?.revision, clear: profileClearOrigins[id]?.at,
                             conversation: groupConversationStarts[id]?.since, automation: automationRuntime.epoch(id))
            }, fetch: { [self] batch in
                try await readGroupMetadata(batch, records: byPID, agySnapshot: agySnapshot, priority: priority)
            })
        } else {
            rows = try await readGroupMetadata(prepared, records: byPID, agySnapshot: agySnapshot, priority: priority)
        }
        try Task.checkCancellation()
        guard epoch == observationEpoch else { throw CancellationError() }
        // The caller's complete selection is the ambiguity boundary, even
        // when its results arrived from multiple overlapping batches.
        let directories = CodexDirectoryObservation.unique(rows.compactMapValues(\.codexObservation))
        return prepared.compactMap { input in
            guard var row = rows[input.session.id] else { return nil }
            row.session = input.session
            row.codexObservation = directories[row.id]
            row.codexDirectory = row.codexObservation?.directory
            return (row, input.environment)
        }
    }

    private func readGroupMetadata(_ inputs: [SessionMetadataInput], records: [Int32: ProcessRecord], agySnapshot: [String: AgyState],
                                   priority: TaskPriority) async throws -> SessionMetadataObservations.Rows {
        let registry = claudeRegistryReader, codexReader = codexGroupReader
        let rows = try await sessionMetadataReads.map(inputs, priority: priority) { input -> (SessionGroupLiveSession, [String: String]?)? in
            let original = input.session, record = input.process, environment = input.environment
            var row = SessionGroupLiveSession(session: original, conversationID: nil, providerHome: nil)
            switch original.agent {
            case .codex:
                row.providerHome = input.server?.home
                do {
                    if let location = try codexReader(record), UUID(uuidString: location.threadID) != nil {
                        row.conversationID = location.threadID
                        row.providerHome = URL(fileURLWithPath: location.database).deletingLastPathComponent().resolvingSymlinksInPath().path
                    }
                } catch CodexThreadLocationFailure.ambiguous { row.providerIdentityAmbiguous = true }
                catch {}
            case .agy:
                row.providerHome = AgyHookInstaller.file.deletingLastPathComponent().path
                let ids = try? ProcessOpenFiles.agyConversations(pid: record.pid, started: record.started)
                row.providerIdentityAmbiguous = (ids?.count ?? 0) > 1
                row.conversationID = ids?.count == 1 ? ids?.first : agySnapshot[original.id]?.conversationId
            case .claude:
                let registrations: [ClaudeSessionRegistration]
                if let environment {
                    let path = environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude"
                    let home = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                    row.providerHome = home.path
                    registrations = ClaudeSessionRegistry.read(records: [record], directory: home)
                    row.inheritsClaudeConfigHome = environment["CLAUDE_CONFIG_DIR"] == nil
                    row.claudePromptChannel = environment[ClaudePromptBridge.key]
                } else { registrations = registry([record]) }
                let own = registrations.filter { $0.processID == original.id }
                guard !own.contains(where: { $0.kind == "bg" }) else { return nil }
                let ids = Set(own.compactMap(\.conversationID))
                row.providerIdentityAmbiguous = ids.count > 1
                if ids.count == 1, let id = ids.first, UUID(uuidString: id) != nil {
                    row.conversationID = id
                    let matching = own.filter { $0.conversationID == id }
                    if matching.count == 1 {
                        row.messagingName = matching[0].peerName
                        row.claudeRegisteredStatus = matching[0].status
                        row.claudeRegisteredActivity = matching[0].activity
                    }
                }
            case .shell: return nil
            }
            return (row, environment)
        }.compactMap { $0 }
        let homes = Dictionary(inputs.compactMap { input in input.server.map { (input.session.id, $0.home) } },
                               uniquingKeysWith: { first, _ in first })
        let directories = try await readCodexDirectories(rows, records: records, priority: priority, processHomes: homes)
        var result: SessionMetadataObservations.Rows = [:]
        for (var row, _) in rows {
            row.codexObservation = directories[row.id]
            result[row.id] = row
        }
        return result
    }

    /// A report can observe an exact rollout or reuse a corroborated receipt for
    /// its original process. Reading diagnostics must never advance a clear job.
    func diagnosticRows(_ metadata: [(SessionGroupLiveSession, [String: String]?)], records: [Int32: ProcessRecord],
                        targets: [CodexAccountTransitionTarget]) -> [SessionGroupLiveSession] {
        let clears = (try? loadGroupClears())?.flatMap(\.targets)
        return metadata.compactMap { source, environment in
            let original = source.session
            guard let current = sessions[original.id], current.phase != .ended, current.agent == original.agent,
                  current.pid == original.pid, current.started == original.started, current.tty == original.tty,
                  current.cwd == original.cwd, let process = records[current.pid], process.key == current.id,
                  process.agent == current.agent, "/dev/" + process.tty == current.tty else { return nil }
            var row = source
            row.session = current
            row.tabShell = SessionGroupTabShell.observe(current, process: process, records: records, environment: environment)
            guard current.agent == .codex else { return row }
            let managed = targets.filter { target in target.witnesses.contains { $0.pid == current.pid && $0.started == current.started && $0.tty == current.tty } }
            let homes = Set(managed.map(\.home)), processHome = CodexGroupIdentity.home(environment: environment)
            guard !source.providerIdentityAmbiguous, homes.count <= 1,
                  processHome == nil || source.providerHome == nil || processHome == source.providerHome,
                  homes.isEmpty || source.providerHome.map(homes.contains) != false,
                  let home = source.providerHome ?? homes.first, let clears else {
                codexConnectionIndicators.removeValue(forKey: current.id)
                row.conversationID = nil; row.providerIdentityAmbiguous = true
                return row
            }
            row.providerHome = home
            applyCodexDirectory(to: &row, original: original)
            let mcp = groupMCPIdentity(for: current, home: home)
            let status = groupStatusIdentities[current.id]
            var excluded = Set<UUID>()
            if let previous = profileClearOrigins[current.id].flatMap({ UUID(uuidString: $0.id) }) { excluded.insert(previous) }
            for clear in clears where clear.identifies(current) && clear.providerHome == home && (clear.issuedAt != nil || clear.verifiedAt != nil) {
                if let previous = UUID(uuidString: clear.beforeID) { excluded.insert(previous) }
                if let previous = UUID(uuidString: clear.savedID) { excluded.insert(previous) }
            }
            var candidates = Set<UUID>()
            func consider(_ value: String?) {
                if let value, let id = UUID(uuidString: value) { candidates.insert(id) }
            }
            consider(row.conversationID)
            // An explicit approval binding is only a selection until this process
            // also reports activity for the same thread in the current generation.
            if let bound = current.codexApprovalBinding.flatMap({ UUID(uuidString: $0.threadID) }),
               source.providerHome == home, let turn = codexTurns[current.id],
               Date().timeIntervalSince(turn.observedAt) < 10,
               turn.observedAt >= (groupConversationStarts[current.id]?.since ?? .distantPast),
               turn.observedAt >= (profileClearOrigins[current.id]?.at ?? .distantPast),
               UUID(uuidString: turn.state.threadID) == bound { candidates.insert(bound) }
            if let status, status.home == home, status.matches(current, home: home), status.matchesTitle(current) {
                consider(status.conversationID)
                if let old = status.contradictedRollout { excluded.insert(old) }
            }
            if let id = mcp?.conversationID { candidates.insert(id) }
            for target in managed {
                for witness in target.witnesses where witness.pid == current.pid && witness.started == current.started && witness.tty == current.tty {
                    consider(witness.threadID)
                }
            }
            candidates.subtract(excluded)
            candidates = candidates.filter { !isRetiredCodexConversation(current.id, id: $0) }
            row.providerIdentityAmbiguous = candidates.count > 1
            row.conversationID = candidates.count == 1 ? candidates.first?.uuidString.lowercased() : nil
            updateCodexConnectionIndicator(&row, excluding: excluded)
            return row
        }
    }
}
