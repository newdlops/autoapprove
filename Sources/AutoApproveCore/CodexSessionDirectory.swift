import Foundation

/// Keyed by the runtime (PID and process start time). Never store a screen,
/// command line, title or prompt. A saved UUID is a lookup hint only.
struct CodexSessionDirectory: Codable, Equatable {
    static let key = "codexSessionDirectories.v1"
    let tty: String
    let terminal: TerminalKind
    let tab: UUID?
    let home: String
    let id: UUID
    let cwd: String
    var retired = false

    func matches(_ session: AgentSession, home: String, tab: UUID?) -> Bool {
        session.agent == .codex && session.phase != .ended && session.tty == tty && session.terminal == terminal &&
            self.home == home && (self.tab == nil || self.tab == tab)
    }
}

/// One bounded connection and at most one loaded-thread inventory per home
/// for the whole observation, including tabs with duplicate abbreviated names.
struct CodexSessionDirectoryReader {
    var connected: (Int32, String) -> Bool
    var read: (String, String) -> JSONObject?
    var loaded: (String) throws -> [String]
    var names: (CodexConversationScope) -> CodexGroupNamedConversation.Names? = {
        CodexGroupNamedConversation.names(home: $0.home, cwd: $0.cwd)
    }

    static func live() -> Self {
        let connections = CodexThreadSettingsConnection(timeout: 2)
        var inventories: [String: Result<[String], Error>] = [:]
        var indexes: [CodexConversationScope: CodexGroupNamedConversation.Names] = [:]
        return Self(connected: { pid, home in
            CodexServerLocation.connectedHome(pid: pid, hints: [home]) == home
        }, read: { connections.read(home: $0, id: $1) }, loaded: { home in
            if let cached = inventories[home] { return try cached.get() }
            let result = Result {
                guard let server = connections.server(home: home) else { throw CancellationError() }
                return try CodexSubagentApprovals.loadedThreadIDs(server)
            }
            inventories[home] = result
            return try result.get()
        }, names: { scope in
            if let names = indexes[scope] { return names }
            let names = CodexGroupNamedConversation.names(home: scope.home, cwd: scope.cwd)
            indexes[scope] = names
            return names
        })
    }

    func resolve(_ session: AgentSession, home: String, tab: UUID?, observed: UUID?,
                 saved: CodexSessionDirectory?, resume: UUID?) -> CodexSessionDirectory? {
        guard let title = session.terminalTitle, !title.isEmpty, TerminalProfileEntry.path(home),
              connected(session.pid, home) else { return nil }
        if let saved, !saved.matches(session, home: home, tab: tab), observed == nil { return nil }
        let previous = saved.flatMap { $0.matches(session, home: home, tab: tab) ? $0 : nil }
        let binding = session.codexApprovalBinding.flatMap { UUID(uuidString: $0.threadID) }
        let id: UUID
        if let observed {
            id = observed
        } else if let previous, !previous.retired {
            id = previous.id
        } else if previous == nil, let launch = resume ?? binding {
            id = launch
        } else {
            guard CodexProfileConversationBinding.terminalName(title, cwd: session.cwd) != nil,
                  let nameID = names(.init(home: home, cwd: session.cwd))?.lookup(
                    title: title, cwd: session.cwd, resumed: nil, loadedIDs: { [] }),
                  let named = UUID(uuidString: nameID) else { return nil }
            id = named
        }
        guard previous?.retired != true || previous?.id != id,
              observed != nil || binding == nil || binding == id else { return nil }
        let uuid = id.uuidString.lowercased()
        // The TUI's original directory and the thread's current cwd can be
        // completely unrelated. Look up the UUID before checking the folder.
        guard let thread = read(home, uuid), CodexQueueTransport.matchesThread(thread, id: uuid, expectedDirectory: nil),
              let cwd = thread["cwd"] as? String, let name = thread["name"] as? String,
              CodexGroupNamedConversation.labels(title: title, cwd: cwd).contains(CodexGroupNamedConversation.rendered(name)),
              names(.init(home: home, cwd: cwd))?.lookup(title: title, cwd: cwd, resumed: id,
                                                        loadedIDs: { try loaded(home) }) == uuid else { return nil }
        return CodexSessionDirectory(tty: session.tty, terminal: session.terminal, tab: tab, home: home, id: id, cwd: cwd)
    }
}

extension ApprovalEngine {
    func saveCodexDirectories(_ values: [String: CodexSessionDirectory]) {
        guard values != codexDirectories else { return }
        codexDirectories = values
        reconcileCodexStatusObserver()
        do {
            let data = try JSONEncoder().encode(values)
            try store.set(CodexSessionDirectory.key, String(decoding: data, as: UTF8.self))
        } catch {
            log(AuditEvent(sessionID: "system", summary: "Codex 세션 폴더 저장", outcome: error.localizedDescription, source: "세션 프로필"))
        }
    }

    func rememberCodexDirectories(_ rows: [SessionGroupLiveSession]) {
        var next = codexDirectories
        for row in rows where row.session.agent == .codex && !row.providerIdentityAmbiguous {
            guard let id = row.conversationID.flatMap(UUID.init(uuidString:)),
                  let home = row.providerHome, TerminalProfileEntry.path(home), TerminalProfileEntry.path(row.workingDirectory),
                  !isRetiredCodexConversation(row.id, id: id) else { continue }
            next[row.id] = .init(tty: row.session.tty, terminal: row.session.terminal, tab: row.tabShell?.terminalSessionID,
                                 home: home, id: id, cwd: row.workingDirectory)
        }
        saveCodexDirectories(next)
    }

    func isRetiredCodexConversation(_ runtime: String, id: UUID) -> Bool {
        if invalidatedGroupConversationIDs[runtime]?.contains(id) == true { return true }
        guard let saved = codexDirectories[runtime] else { return false }
        return saved.retired && saved.id == id
    }

    func retireCodexDirectory(_ runtime: String) {
        codexConnectionIndicators.removeValue(forKey: runtime)
        guard var saved = codexDirectories[runtime], !saved.retired else { return }
        saved.retired = true
        var next = codexDirectories
        next[runtime] = saved
        saveCodexDirectories(next)
    }

    func applyCodexDirectory(to row: inout SessionGroupLiveSession, original: AgentSession) {
        guard let proof = row.codexDirectory else { return }
        let pendingMCP = groupMCPIdentities.values.contains {
            $0.runtimeID == row.id && $0.home == proof.home && groupMCPClock() - $0.observedAt < Self.groupMCPIdentityLifetime
        }
        guard let home = row.providerHome, !row.providerIdentityAmbiguous,
              proof.matches(row.session, home: home, tab: row.tabShell?.terminalSessionID),
              !isRetiredCodexConversation(row.id, id: proof.id),
              !pendingMCP || groupMCPIdentity(for: row.session, home: home)?.conversationID == proof.id,
              row.conversationID.map({ UUID(uuidString: $0) == proof.id }) ?? true,
              row.session.codexApprovalBinding?.threadID == original.codexApprovalBinding?.threadID,
              let label = CodexProfileConversationBinding.terminalName(original.terminalTitle, cwd: proof.cwd),
              label == CodexProfileConversationBinding.terminalName(row.session.terminalTitle, cwd: proof.cwd)
        else { row.codexDirectory = nil; return }
        row.conversationID = proof.id.uuidString.lowercased()
    }

    func readCodexDirectories(_ rows: [(SessionGroupLiveSession, [String: String]?)], records: [Int32: ProcessRecord],
                              priority: TaskPriority) async throws -> [String: CodexSessionDirectory] {
        let saved = codexDirectories
        let reader = codexDirectoryReader, arguments = processArgumentsReader
        let inputs = rows.compactMap { row, environment -> (AgentSession, ProcessRecord, String, UUID?, UUID?)? in
            let session = row.session
            guard session.agent == .codex, [.terminal, .iterm].contains(session.terminal),
                  session.terminalTitle != nil, !row.providerIdentityAmbiguous, let home = row.providerHome,
                  home == CodexGroupIdentity.home(environment: environment), let process = records[session.pid],
                  process.key == session.id else { return nil }
            let tab = SessionGroupTabShell.observe(session, process: process, records: records, environment: environment)
            let mcp = groupMCPIdentity(for: session, home: home)
            let observed = row.conversationID.flatMap(UUID.init(uuidString:)) ?? mcp?.conversationID
            return (session, process, home, tab?.terminalSessionID, observed)
        }
        guard !inputs.isEmpty else { return [:] }
        // Each home owns its connection and name indexes for this pass only.
        let batches = Dictionary(grouping: inputs, by: { $0.2 })
        let results = try await sessionMetadataReads.map(Array(batches.values), priority: priority) { batchInputs in
            let batch = reader()
            var result: [String: CodexSessionDirectory] = [:]
            for (session, process, home, tab, observed) in batchInputs {
                let resume = observed == nil && saved[session.id] == nil
                    ? arguments(process).flatMap(SessionRestartCommand.codexResumeID(arguments:)) : nil
                result[session.id] = batch.resolve(session, home: home, tab: tab, observed: observed,
                                                   saved: saved[session.id], resume: resume)
            }
            return result
        }
        try Task.checkCancellation()
        let matches = results.reduce(into: [String: CodexSessionDirectory]()) { $0.merge($1) { first, _ in first } }
        return matches.filter { runtime, value in
            (saved[runtime] == codexDirectories[runtime] || codexDirectories[runtime] == value) &&
                !matches.contains { $0.key != runtime && $0.value.home == value.home && $0.value.id == value.id }
        }
    }
}
