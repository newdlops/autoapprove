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

/// The server already returned these fields when proving the directory. Only
/// carry complete settings through the current profile capture, never to disk.
struct CodexDirectoryObservation: Equatable, Sendable {
    let directory: CodexSessionDirectory
    let runtime: String
    let settings: SessionGroupModelSettings?

    init(_ directory: CodexSessionDirectory, runtime: String, thread: JSONObject) {
        self.directory = directory
        self.runtime = runtime
        guard let model = thread["model"] as? String, let effort = thread["reasoningEffort"] as? String,
              thread["serviceTier"] != nil else { settings = nil; return }
        var value = SessionGroupModelSettings(model: model, reasoningEffort: effort, source: "codex_thread_read",
            recordedAt: (thread["updatedAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
        value.serviceTier = thread["serviceTier"] as? String
        settings = value
    }

    static func unique(_ observations: [String: Self]) -> [String: Self] {
        var counts: [String: [UUID: Int]] = [:]
        for item in observations.values {
            counts[item.directory.home, default: [:]][item.directory.id, default: 0] += 1
        }
        return observations.filter { counts[$0.value.directory.home]?[$0.value.directory.id] == 1 }
    }

    func profileSettings(for live: SessionGroupLiveSession) -> SessionGroupModelSettings? {
        guard live.id == runtime, live.codexDirectory == directory, !directory.retired,
              live.providerHome == directory.home, live.session.agent == .codex,
              live.session.tty == directory.tty, live.session.terminal == directory.terminal,
              live.conversationID.flatMap(UUID.init(uuidString:)) == directory.id else { return nil }
        return settings
    }
}

/// Workers never share a socket. They do share the name index and loaded IDs
/// for the same home, so ambiguous labels get one consistent answer per pass.
private final class CodexDirectoryIndex: @unchecked Sendable {
    private let inventoryLock = NSLock()
    private let namesLock = NSLock()
    private var inventories: [String: Result<[String], Error>] = [:]
    private final class Lookup {
        let lock = NSLock()
        var complete = false
        var value: CodexGroupNamedConversation.Names?
    }
    private var names: [CodexConversationScope: Lookup] = [:]

    func sharingIndex(_ reader: CodexSessionDirectoryReader) -> CodexSessionDirectoryReader {
        var copy = reader
        copy.loaded = { home in
            try self.inventoryLock.withLock {
                let inventory = self.inventories[home] ?? Result { try reader.loaded(home) }
                self.inventories[home] = inventory
                return try inventory.get()
            }
        }
        copy.names = { scope in
            let lookup = self.namesLock.withLock {
                let value = self.names[scope] ?? Lookup()
                self.names[scope] = value
                return value
            }
            return lookup.lock.withLock {
                if !lookup.complete {
                    lookup.value = reader.names(scope)
                    lookup.complete = true
                }
                return lookup.value
            }
        }
        return copy
    }
}

struct CodexSessionDirectoryReader {
    var connected: (Int32, String) -> Bool
    var read: (String, String) -> JSONObject?
    var loaded: (String) throws -> [String]
    var names: (CodexConversationScope) -> CodexGroupNamedConversation.Names? = {
        CodexGroupNamedConversation.names(home: $0.home, cwd: $0.cwd)
    }

    static func live() -> Self {
        CodexDirectoryIndex().sharingIndex(transport())
    }

    static func transport() -> Self {
        let connections = CodexThreadSettingsConnection(timeout: 2)
        return Self(connected: { pid, home in
            CodexServerLocation.connectedHome(pid: pid, hints: [home]) == home
        }, read: { connections.read(home: $0, id: $1) }, loaded: { home in
            guard let server = connections.server(home: home) else { throw CancellationError() }
            return try CodexSubagentApprovals.loadedThreadIDs(server)
        })
    }

    func resolve(_ session: AgentSession, home: String, tab: UUID?, observed: UUID?,
                 saved: CodexSessionDirectory?, resume: UUID?) -> CodexSessionDirectory? {
        observe(session, home: home, tab: tab, observed: observed, saved: saved, resume: resume)?.directory
    }

    func observe(_ session: AgentSession, home: String, tab: UUID?, observed: UUID?,
                 saved: CodexSessionDirectory?, resume: UUID?) -> CodexDirectoryObservation? {
        let title = session.terminalTitle ?? ""
        guard !title.isEmpty || observed != nil, TerminalProfileEntry.path(home),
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
        guard previous?.retired != true || previous?.id != id else { return nil }
        // An old approval selection is not the tab's identity. When no live
        // process receipt is available, require the exact saved tab and the
        // loaded replacement. Still check the root and unique title below.
        if observed == nil, let binding, binding != id {
            guard let tab, previous?.tab == tab, previous?.id == id, previous?.retired == false,
                  let inventory = try? loaded(home) else { return nil }
            let active = Set(inventory.compactMap(UUID.init(uuidString:)))
            guard active.contains(id), !active.contains(binding) else { return nil }
        }
        let uuid = id.uuidString.lowercased()
        // The TUI's original directory and the thread's current cwd can be
        // completely unrelated. Look up the UUID before checking the folder.
        guard let thread = read(home, uuid), CodexQueueTransport.matchesThread(thread, id: uuid, expectedDirectory: nil),
              let cwd = thread["cwd"] as? String, TerminalProfileEntry.path(cwd) else { return nil }
        if observed == id && CodexProfileConversationBinding.terminalName(title, cwd: cwd) == nil {
            // A direct process or matched MCP receipt and the connected server
            // establish identity without a visible title. Reject unloaded roots.
            guard (try? loaded(home).contains(where: { UUID(uuidString: $0) == id })) == true else { return nil }
        } else {
            guard let name = thread["name"] as? String,
                  CodexGroupNamedConversation.labels(title: title, cwd: cwd).contains(CodexGroupNamedConversation.rendered(name)),
                  names(.init(home: home, cwd: cwd))?.lookup(title: title, cwd: cwd, resumed: id,
                                                            loadedIDs: { try loaded(home) }) == uuid else { return nil }
        }
        let directory = CodexSessionDirectory(tty: session.tty, terminal: session.terminal, tab: tab, home: home, id: id, cwd: cwd)
        return CodexDirectoryObservation(directory, runtime: session.id, thread: thread)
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
              original.terminalTitle == row.session.terminalTitle ||
                (CodexProfileConversationBinding.terminalName(original.terminalTitle, cwd: proof.cwd) != nil &&
                 CodexProfileConversationBinding.terminalName(original.terminalTitle, cwd: proof.cwd) ==
                 CodexProfileConversationBinding.terminalName(row.session.terminalTitle, cwd: proof.cwd))
        else { row.codexDirectory = nil; return }
        row.conversationID = proof.id.uuidString.lowercased()
    }

    func readCodexDirectories(_ rows: [(SessionGroupLiveSession, [String: String]?)], records: [Int32: ProcessRecord],
                              priority: TaskPriority, processHomes: [String: String]? = nil) async throws -> [String: CodexDirectoryObservation] {
        let saved = codexDirectories
        let reader = codexDirectoryReader, arguments = processArgumentsReader
        let inputs = rows.compactMap { row, environment -> (AgentSession, ProcessRecord, String, UUID?, UUID?)? in
            let session = row.session
            guard session.agent == .codex, [.terminal, .iterm].contains(session.terminal),
                  !row.providerIdentityAmbiguous, let home = row.providerHome,
                  home == (processHomes.map { $0[session.id] } ?? CodexGroupIdentity.home(environment: environment)),
                  let process = records[session.pid],
                  process.key == session.id else { return nil }
            let tab = SessionGroupTabShell.observe(session, process: process, records: records, environment: environment)
            let mcp = groupMCPIdentity(for: session, home: home)
            let observed = row.conversationID.flatMap(UUID.init(uuidString:)) ?? mcp?.conversationID
            return (session, process, home, tab?.terminalSessionID, observed)
        }
        guard !inputs.isEmpty else { return [:] }
        // Most tabs share one home. Split large homes as well, within the
        // existing metadata queue's global concurrency limit.
        let batches = Dictionary(grouping: inputs, by: { $0.2 }).values.flatMap { group in
            let index = CodexDirectoryIndex()
            let size = max(2, (group.count + SessionMetadataReads.limit - 1) / SessionMetadataReads.limit)
            return stride(from: 0, to: group.count, by: size).map { offset in
                (index, group[offset..<min(group.count, offset + size)])
            }
        }
        let results = try await sessionMetadataReads.map(batches, priority: priority) { index, batchInputs in
            let batch = index.sharingIndex(reader())
            var result: [String: CodexDirectoryObservation] = [:]
            for (session, process, home, tab, observed) in batchInputs {
                let resume = observed == nil && saved[session.id] == nil
                    ? arguments(process).flatMap(SessionRestartCommand.codexResumeID(arguments:)) : nil
                result[session.id] = batch.observe(session, home: home, tab: tab, observed: observed,
                                                   saved: saved[session.id], resume: resume)
            }
            return result
        }
        try Task.checkCancellation()
        let matches = results.reduce(into: [String: CodexDirectoryObservation]()) { $0.merge($1) { first, _ in first } }
        let current = matches.filter { runtime, observation in
            saved[runtime] == codexDirectories[runtime] || codexDirectories[runtime] == observation.directory
        }
        return processHomes == nil ? CodexDirectoryObservation.unique(current) : current
    }
}
