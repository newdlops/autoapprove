import Foundation

/// One list belongs to one server and one working directory. It contains
/// candidates, never a choice for a particular tab.
struct CodexConversationScope: Hashable, Sendable {
    let home: String
    let cwd: String
}

extension ApprovalEngine {
    /// Join concurrent reads, including those from different features. Remove
    /// the task before publishing its result so the next observation is fresh.
    func liveConversations(_ target: CodexReplyTarget, cwd: String) async throws -> [CodexQueueConversation] {
        try Task.checkCancellation()
        let key = CodexConversationScope(home: target.home, cwd: cwd)
        let epoch = observationEpoch
        let task: Task<[CodexQueueConversation], Error>
        if let pending = conversationListReads[key] {
            task = pending
        } else {
            task = Task {
                defer { if observationEpoch == epoch { conversationListReads[key] = nil } }
                try Task.checkCancellation()
                return try await codexQueue.conversations(target, cwd)
            }
            conversationListReads[key] = task
        }
        let values = try await task.value
        try Task.checkCancellation()
        guard epoch == observationEpoch, !remoteInputStopped else { throw CancellationError() }
        return values
    }

    /// A valid UUID alone cannot revive a cleared conversation, even if it is
    /// still listed, named or present in the launch arguments.
    func currentCodexID(_ runtime: String, _ value: String?) -> UUID? {
        guard let value, let id = UUID(uuidString: value),
              !isRetiredCodexConversation(runtime, id: id),
              groupStatusIdentities[runtime]?.contradictedRollout != id,
              profileClearOrigins[runtime].flatMap({ UUID(uuidString: $0.id) }) != id else { return nil }
        return id
    }

    func namedConversation(_ session: AgentSession, title: String?, cwd: String,
                           in conversations: [CodexQueueConversation]) -> CodexQueueConversation? {
        guard let match = CodexProfileConversationBinding.match(title: title, cwd: cwd, conversations: conversations),
              currentCodexID(session.id, match.id) != nil else { return nil }
        return match
    }

    /// History and approval connection have different final actions but must
    /// agree on the live name, process, folder and server used for the lookup.
    func currentNamedConversation(_ session: AgentSession) async throws -> (id: String, home: String, name: String)? {
        let target = try await questionTransport.queueHome(session)
        try validateCodexQueueSession(session, threadID: nil)
        let items = try await liveConversations(target, cwd: session.cwd)
        try validateCodexQueueSession(session, threadID: nil)
        guard let current = sessions[session.id],
              let match = namedConversation(current, title: current.terminalTitle, cwd: current.cwd, in: items),
              let name = match.name else { return nil }
        return (match.id, target.home, name.precomposedStringWithCanonicalMapping)
    }

    /// A profile lookup and the group reader can use the same first frame.
    /// Confirmation always reads a fresh frame on the original TTY.
    func conversationFrame(_ session: AgentSession, includeTitle: Bool = true) async -> TerminalScreen? {
        await conversationFrames([session], includeTitle: includeTitle)[session.id]
    }

    /// One host timeout per pass, not one per missing ID. Never pair by array order.
    func conversationFrames(_ originals: [AgentSession], includeTitle: Bool = true) async -> [String: TerminalScreen] {
        var result: [String: TerminalScreen] = [:]
        for host in [ScreenHost.terminal, .iterm] {
            let rows = originals.filter { $0.terminal == host.kind && remoteCanRead($0) }
            guard !rows.isEmpty, !Task.isCancelled, let adapter = screenAdapters[host] else { continue }
            let owners = Dictionary(grouping: rows, by: \.tty)
            let targets = rows.filter { owners[$0.tty]?.count == 1 }.map {
                ScreenTarget(tty: $0.tty, handle: $0.screenHandle, sourcePID: $0.pid, sourceStarted: $0.started)
            }
            let read = (includeTitle ? adapter.identityScreens : adapter.validationScreens) ?? adapter.screens
            guard !targets.isEmpty, let snapshot = try? await adapter.isolatedRead(host, { try read(targets) }),
                  !snapshot.failures.contains(where: { $0.tty == nil }) else { continue }
            if targets.count == 1, !snapshot.failures.isEmpty || snapshot.screens.count != 1 { continue }
            let failed = Set(snapshot.failures.compactMap(\.tty))
            for (tty, frames) in Dictionary(grouping: snapshot.screens, by: \.tty) {
                guard !failed.contains(tty), frames.count == 1, let group = owners[tty], group.count == 1,
                      let session = group.first else { continue }
                result[session.id] = frames.first
            }
        }
        return result
    }

    func groupNamedConversation(_ original: AgentSession, checkResumeTitle: Bool = false) async -> (id: String, home: String, name: String)? {
        guard original.agent == .codex, let first = await conversationFrame(original) else { return nil }
        return await verifiedTabName(original, first: first, checkResumeTitle: checkResumeTitle)
    }

    private func verifiedTabName(_ original: AgentSession, first: TerminalScreen,
                                 checkResumeTitle: Bool) async -> (id: String, home: String, name: String)? {
        guard let candidate = await tabNameCandidate(original, first: first, checkResumeTitle: checkResumeTitle),
              let last = await conversationFrame(original), confirmsTabName(original, candidate, last: last) else { return nil }
        return candidate
    }

    private func tabNameCandidate(_ original: AgentSession, first: TerminalScreen,
                                  checkResumeTitle: Bool) async -> (id: String, home: String, name: String)? {
        guard let title = CodexGroupNamedConversation.title(in: first, cwd: original.cwd),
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
        guard currentCodexID(original.id, id) != nil, CodexGroupNamedConversation.compatible(first, id: id),
              (try? await codexQueue.validate(server, original.cwd)) != nil else { return nil }
        return (id, home, name)
    }

    private func confirmsTabName(_ original: AgentSession, _ candidate: (id: String, home: String, name: String),
                                 last: TerminalScreen) -> Bool {
        guard CodexGroupNamedConversation.compatible(last, id: candidate.id),
              let title = CodexGroupNamedConversation.title(in: last, cwd: original.cwd),
              CodexProfileConversationBinding.terminalName(title, cwd: original.cwd) == candidate.name else { return false }
        return currentCodexID(original.id, candidate.id) != nil
    }

    func profileTabNames(_ targets: [AgentSession]) async throws -> [String: (id: String, home: String)] {
        let first = await conversationFrames(targets)
        let pending = targets.filter { first[$0.id] != nil }
        guard !pending.isEmpty else { return [:] }
        let names = try await sessionMetadataReads.mapAsync(pending, priority: .userInitiated) { session -> (id: String, home: String, name: String)? in
            guard let frame = first[session.id] else { return nil }
            return await self.tabNameCandidate(session, first: frame, checkResumeTitle: false)
        }
        let candidates = zip(pending, names).compactMap { session, name in name.map { (session, $0) } }
        let last = await conversationFrames(candidates.map { $0.0 })
        var result: [String: (id: String, home: String)] = [:]
        for (session, candidate) in candidates {
            guard let frame = last[session.id], confirmsTabName(session, candidate, last: frame) else { continue }
            result[session.id] = (candidate.id, candidate.home)
        }
        return result
    }

    /// The terminal tab header can remain readable while its screen is clipped.
    /// Only a unique, loaded server name confirmed on the same TTY can bind it.
    func profileNamedConversation(_ session: AgentSession, home: String?, frame: TerminalScreen?) async -> (id: String, home: String, name: String)? {
        if let frame, let named = await verifiedTabName(session, first: frame, checkResumeTitle: true),
           home == nil || named.home == home { return named }
        guard let title = await profileTabTitles([session])[session.id],
              let name = CodexProfileConversationBinding.terminalName(title, cwd: session.cwd),
              let target = try? await questionTransport.queueHome(session), home == nil || target.home == home,
              let items = try? await liveConversations(target, cwd: session.cwd),
              let match = namedConversation(session, title: title, cwd: session.cwd, in: items),
              !Task.isCancelled,
              let current = await profileTabTitles([session])[session.id],
              CodexProfileConversationBinding.terminalName(current, cwd: session.cwd) == name else { return nil }
        return (match.id, target.home, name)
    }

    func profileTabTitles(_ targets: [AgentSession]) async -> [String: String] {
        var result: [String: String] = [:]
        for host in [ScreenHost.terminal, .iterm] {
            let rows = targets.filter { $0.terminal == host.kind && remoteCanRead($0) }
            guard !rows.isEmpty, let adapter = screenAdapters[host], let read = adapter.profileTitles else { continue }
            let ttys = Array(Set(rows.map(\.tty))).sorted()
            guard let titles = try? await adapter.isolatedRead(host, { try read(ttys) }) else { continue }
            for row in rows { result[row.id] = titles[row.tty] }
        }
        return result
    }
}

struct ProfileConversationRequest {
    let session: AgentSession
    let approval: String?
    let needsName: Bool
    let collectChoices: Bool
    var layoutScope: CodexConversationScope? = nil
}

/// Per capture only. Check the server of each unresolved TTY independently,
/// then read each distinct list once, including failures and the layout pass.
@MainActor final class ProfileConversationBatch {
    struct Source: Sendable {
        let target: CodexReplyTarget
        let validationError: Error?
    }
    private var sources: [String: Result<Source, Error>] = [:]
    private var lists: [CodexConversationScope: Result<[CodexQueueConversation], Error>] = [:]

    func source(for session: AgentSession) throws -> Source {
        guard let value = sources[session.id] else { throw AppError.message("대화 연결을 확인할 수 없습니다.") }
        return try value.get()
    }

    func list(home: String, cwd: String) -> Result<[CodexQueueConversation], Error>? {
        lists[.init(home: home, cwd: cwd)]
    }

    func prepare(_ requests: [ProfileConversationRequest], engine: ApprovalEngine) async throws {
        guard !requests.isEmpty else { return }
        let transport = engine.questionTransport, queue = engine.codexQueue
        let missing = requests.filter { sources[$0.session.id] == nil }
        let resolved = try await engine.sessionMetadataReads.mapAsync(missing, priority: .userInitiated) { request -> Result<Source, Error> in
            let target: CodexReplyTarget
            do { target = try await transport.queueHome(request.session) }
            catch { return .failure(error) }
            if let thread = request.approval {
                var bound = target
                bound.threadID = thread
                do { try await queue.validate(bound, request.session.cwd) }
                catch { return .success(Source(target: target, validationError: error)) }
            }
            return .success(Source(target: target, validationError: nil))
        }
        for (request, value) in zip(missing, resolved) { sources[request.session.id] = value }
        var targets: [CodexConversationScope: CodexReplyTarget] = [:]
        for request in requests {
            guard let source = try? source(for: request.session),
                  request.collectChoices || (request.needsName && (request.approval == nil || source.validationError != nil)) else { continue }
            let scope = request.layoutScope ?? .init(home: source.target.home, cwd: request.session.cwd)
            guard scope.home == source.target.home, lists[scope] == nil else { continue }
            targets[scope] = source.target
        }
        let results = try await engine.sessionMetadataReads.mapAsync(Array(targets), priority: .userInitiated) {
            scope, target -> (CodexConversationScope, Result<[CodexQueueConversation], Error>) in
            do { return (scope, .success(try await engine.liveConversations(target, cwd: scope.cwd))) }
            catch { return (scope, .failure(error)) }
        }
        for (scope, result) in results { lists[scope] = result }
    }

    /// Historical choices are only for the picker. Do not make already
    /// identified tabs wait for history or use history to infer a live ID.
    func appendHistory(to rows: inout [TerminalProfileCandidate], reads: SessionMetadataReads) async throws {
        var indices: [CodexConversationScope: [Int]] = [:]
        for (index, row) in rows.enumerated() where row.entry.agent == "codex" && row.entry.conversationID.isEmpty && row.captureIssue == nil {
            guard let home = row.entry.providerHome else { continue }
            indices[.init(home: home, cwd: row.entry.cwd), default: []].append(index)
        }
        let history = try await reads.map(Array(indices.keys), priority: .userInitiated) { scope in
            (scope, CodexGroupNamedConversation.profileChoices(home: scope.home, cwd: scope.cwd))
        }
        for (scope, choices) in history where !choices.isEmpty {
            for index in indices[scope] ?? [] {
                let liveIDs = Set(rows[index].conversations.map { $0.id.lowercased() })
                rows[index].conversations += choices.filter { !liveIDs.contains($0.id) }
            }
        }
    }
}
