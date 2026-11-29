import Foundation

/// A stopped CLI can return only to its original shell and exact conversation.
/// This record is private runtime state; it never creates a terminal or chooses --last.
public struct SessionExitRecovery: Codable {
    public var session: AgentSession
    public var shell: ProcessRecord
    public var executable: String
    public var conversationID: String?
    /// Older saved plans have no home evidence. Never substitute another login.
    public var codexLaunch: CodexSessionLaunch?
    /// The admission queue runs outside the engine actor. An opt-out can
    /// revoke its original attempt until the final job check completes.
    final class Attempt: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var mayWrite: Bool { lock.withLock { !cancelled } }
    }

    struct OriginalShellChanged: Error { let records: [ProcessRecord] }

    public enum State: String, Codable {
        case ready, scheduled, waitingForShell, launching, awaiting, unavailable, review, cancelled, recovered
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .review
        }
        var pending: Bool { self == .scheduled || self == .waitingForShell }
        var status: String {
            switch self {
            case .launching: return "sending"
            case .waitingForShell: return "scheduled"
            default: return rawValue
            }
        }
    }
    public private(set) var state: State = .ready
    /// Ended rows deliberately display automation as off. Preserve the user's
    /// setting at exit independently of that presentation.
    var automaticAtExit: Bool?
    var mayResumeAutomatically: Bool {
        // An older unavailable record could only have reached that state after an eligible launch.
        automaticCancelled != true && (automaticAtExit ?? (state.pending || state == .unavailable || state == .awaiting))
    }

    mutating func transition(to state: State, after delay: TimeInterval? = nil, detail: String? = nil) {
        self.state = state
        deadline = delay.map { Date().addingTimeInterval($0) }
        session.interruption?.recoveryStatus = state.status
        if let detail { session.interruption?.recoveryDetail = detail }
    }

    static func userEndedClaudeSession(reason: String?) -> Bool {
        // SessionEnd reasons are protocol values, including the legacy permission-mode exit.
        ["clear", "resume", "logout", "prompt_input_exit", "bypass_permissions_disabled"].contains(reason ?? "")
    }

    func replacementProcesses(in records: [ProcessRecord], byPID: inout [Int32: ProcessRecord]?) -> [ProcessRecord] {
        let candidates = records.filter { $0.tty == shell.tty && $0.agent != nil && $0.key != session.id }
        guard !candidates.isEmpty else { return [] }
        if byPID == nil { byPID = ProcessDiscovery.index(records) }
        guard let byPID else { return [] }
        return candidates.filter { candidate in
            let chain = ProcessDiscovery.ancestors(of: candidate.parent, byPID: byPID)
            guard let original = chain.firstIndex(where: { $0.key == shell.key }) else { return false }
            return !chain[..<original].contains(where: { $0.agent != nil })
        }
    }
    public var deadline: Date?
    public var attempts: Int = 0
    /// An explicit opt-out after launch must not enable automation on the replacement CLI.
    /// Missing in older saved plans: preserve their original recovery behavior.
    public var automaticCancelled: Bool?
    public init(session: AgentSession, process: ProcessRecord, shell: ProcessRecord, conversationID: String?) {
        self.session = session; self.shell = shell; executable = process.executable
        self.conversationID = conversationID.flatMap { UUID(uuidString:$0)?.uuidString.lowercased() }
    }
    static let shellNames = ["zsh", "bash", "sh", "fish", "tcsh", "csh", "dash", "ksh"]
    static let scriptShellNames = shellNames.joined(separator: "|")

    private static func shellName(_ record: ProcessRecord) -> String {
        if record.executable.hasPrefix("-") && !record.executable.contains("/") { return String(record.executable.dropFirst()) }
        let component = (record.executable as NSString).lastPathComponent
        // Dot/empty paths need current-directory resolution; embedded NULs
        // retain Foundation's legacy truncation. Ordinary names need no stat.
        return component.isEmpty || component == "." || component == ".." || record.executable.utf8.contains(0)
            ? URL(fileURLWithPath: record.executable).lastPathComponent : component
    }
    public static func isShell(_ record: ProcessRecord) -> Bool { shellNames.contains(shellName(record)) }

    static func commandLine(_ quotedCommand: String, for shell: ProcessRecord) -> String {
        // csh/tcsh perform history expansion even within a single-quoted word.
        let name = shellName(shell)
        return name == "csh" || name == "tcsh" ? quotedCommand.replacingOccurrences(of: "!", with: "\\!") : quotedCommand
    }

    public static func conversation(in screen: String) -> String? {
        let pattern = #"^To continue this session, run codex resume ([0-9a-fA-F-]{36})\s*$"#
        for line in PromptDetector.normalizedLines(screen).suffix(40).reversed() {
            let text = line.trimmingCharacters(in:.whitespaces)
            if let range = text.range(of:pattern,options:.regularExpression) {
                let value = text[range].split(whereSeparator:{$0.isWhitespace}).last.map(String.init) ?? ""
                if let uuid = UUID(uuidString:value) { return uuid.uuidString.lowercased() }
            }
        }
        return nil
    }
    public static func emptyShellPrompt(_ screen: String) -> Bool {
        let lines = PromptDetector.normalizedLines(screen)
        guard let row = lines.last?.trimmingCharacters(in: .whitespaces),
              !row.isEmpty, row.count < 1000 else { return false }
        if ["❯", "›", "❱"].contains(row) {
            let previous = lines.dropLast().last?.trimmingCharacters(in: .whitespaces) ?? ""
            return !previous.hasPrefix("───") && !previous.hasPrefix("━━━")
        }
        guard let last = row.last, "$%#❯➜".contains(last) else { return false }
        return !row.hasPrefix("›") && !row.hasPrefix("❯") && !row.hasPrefix("API Error:") && !row.hasPrefix("■")
    }
    public static func foregroundShell(in records:[ProcessRecord],tty:String)->ProcessRecord? {
        let shells=records.filter {$0.tty==tty && $0.isForeground && isShell($0)}
        guard shells.count==1,let shell=shells.first else{return nil}
        // Count by the selected shell's foreground group. A stale per-record
        // tpgid must not hide a conflicting job in that same group.
        let foreground=records.filter {$0.tty==tty && $0.processGroup==shell.foregroundGroup}
        let ancestors=Set(ProcessDiscovery.ancestors(of:shell.parent,records:records).filter {
            $0.tty==tty && ($0.executable as NSString).lastPathComponent=="login"
        }.map(\.key))
        guard foreground.allSatisfy({$0.key==shell.key || ancestors.contains($0.key)}) else{return nil}
        return shell
    }
    public func verifiedShell(in records: [ProcessRecord]) -> ProcessRecord? {
        guard !records.contains(where:{$0.pid == session.pid && $0.started == session.started}),
              let live = records.first(where:{$0.pid == shell.pid && $0.started == shell.started && $0.tty == shell.tty}),
              Self.isShell(live), live.isForeground else { return nil }
        guard Self.foregroundShell(in:records,tty:live.tty)?.key==live.key else{return nil}
        return live
    }
    public var command: String? {
        guard let conversationID, UUID(uuidString:conversationID) != nil,
              (executable.hasPrefix("/") || (session.agent == .claude && executable == "claude")),
              !executable.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains),
              session.agent == .codex || session.agent == .claude else { return nil }
        let args = session.agent == .codex ? [executable,"resume",conversationID,CodexCapacityStop.resumeText]
            : [executable,"--resume",conversationID,CodexCapacityStop.resumeText]
        return Self.commandLine(args.map(HookInstaller.quote).joined(separator: " "), for: shell)
    }
}
