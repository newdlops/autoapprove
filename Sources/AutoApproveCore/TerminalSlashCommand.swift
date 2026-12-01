import Foundation

/// Evidence for a submitted CLI slash command. Rendering the input or clearing
/// the composer alone is not evidence that the CLI handled the command.
package struct TerminalSlashCommand {
    package enum Result { case pending, confirmed, rejected }
    let text: String
    let name: String
    let agent: AgentKind
    let cwd: String
    let before: String
    let draft: SystemSafetyComposer?
    private let rowsBefore: [String]

    static func commandName(in text: String) -> String? {
        guard let token = text.split(whereSeparator: \.isWhitespace).first,
              token.first == "/", !token.dropFirst().contains("/") else { return nil }
        return token.dropFirst().lowercased()
    }

    package init?(_ text: String, session: AgentSession, before: String) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.agent != .shell, let name = Self.commandName(in: line) else { return nil }
        self.text = line
        self.name = name
        self.agent = session.agent
        self.cwd = session.cwd
        self.before = before
        self.rowsBefore = Self.rows(before)
        self.draft = SystemSafetyComposer.capture(before, agent: session.agent, text: line)
    }

    private static func rows(_ screen: String) -> [String] {
        PromptDetector.normalizedLines(screen).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func composer(_ row: String) -> String? {
        let markers = agent == .codex ? "›»" : "❯"
        guard let first = row.first, markers.contains(first) else { return nil }
        return row.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    package func ownsDraft(_ screen: String) -> Bool {
        guard draft?.draftReady(screen) == true else { return false }
        return Self.rows(screen).compactMap(composer).last == text
    }

    package func result(in screen: String) -> Result {
        let rows = Self.rows(screen)
        guard rows != rowsBefore else { return .pending }
        // Inspect only added rows. Reflowed history and an old error message
        // must not acknowledge or reject a second invocation of the command.
        var counts = rowsBefore.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let added = rows.filter { row in
            if let count = counts[row], count > 0 { counts[row] = count - 1; return false }
            return true
        }
        let hasDraft = rows.compactMap(composer).last == text
        let error = added.contains { row in
            guard composer(row) == nil, row != text else { return false }
            let lower = row.lowercased()
            return lower.contains("/" + name) && (["unrecognized", "unknown command", "invalid command", "command not found", "알 수 없는 명령"].contains(where: lower.contains) || lower.hasPrefix("■ usage:"))
        }
        if error { return .rejected }
        if hasDraft || added.isEmpty { return .pending }
        let newOutput = added.filter { row in composer(row) == nil }.map { $0.lowercased() }
        switch name {
        case "status":
            if agent == .codex {
                return CodexStatusIdentity(screen: before).freshThread(in: CodexStatusIdentity.cards(screen)) != nil ? .confirmed : .pending
            }
            return SessionGroupTerminalStatus.freshConversationID(before: before, after: screen, agent: agent) == nil ? .pending : .confirmed
        case "pwd":
            return CodexStatusIdentity.directoryBoundary(screen, cwd: cwd) == .ready && CodexStatusIdentity.directoryBoundary(before, cwd: cwd) != .ready ? .confirmed : .pending
        case "clear", "new":
            if agent == .codex && !CodexStatusIdentity.isWelcomeReset(before) && CodexStatusIdentity.isWelcomeReset(screen) { return .confirmed }
            return .pending // The caller also checks the original CLI's conversation ID.
        case "exit", "quit":
            return .pending // The caller verifies that the original process exited.
        case "rename":
            let title = text.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces).lowercased()
            if !title.isEmpty && newOutput.contains(where: { $0.contains("renamed") && $0.contains(title) }) { return .confirmed }
        case "compact":
            if newOutput.contains(where: { $0.contains("context compacted") || $0.contains("conversation compacted") }) { return .confirmed }
        case "goal":
            let pause = text.lowercased() == "/goal pause", resume = text.lowercased() == "/goal resume"
            if newOutput.contains(where: { (pause && $0.contains("goal paused")) || (resume && $0.contains("pursuing goal")) }) { return .confirmed }
        default:
            break
        }
        let words = name == "permissions" ? "permission" : name.split(separator: "-").joined(separator: " ")
        let control = rows.suffix(12).contains { row in
            let lower = row.lowercased()
            return ["esc to cancel","esc to go back","esc to dismiss","press esc","enter to select","enter to confirm","enter to submit","enter select","esc back"].contains(where: lower.contains)
        }
        if control && !words.isEmpty && added.contains(where: { row in
            !row.contains("/") && row.localizedCaseInsensitiveContains(words)
        }) { return .confirmed }
        let pager = rows.suffix(8)
        if pager.contains("q close") && !rowsBefore.suffix(8).contains("q close") &&
            pager.contains(where: { $0.contains("to scroll") && $0.contains("to page") }) { return .confirmed }
        // For custom commands, require the exact newly committed command with
        // new CLI output after it, above the next composer.
        guard let next = rows.lastIndex(where: { composer($0) != nil }),
              let echo = rows[..<next].lastIndex(where: { $0 == text || composer($0) == text }),
              added.contains(rows[echo]) else { return .pending }
        let responded = rows[(echo + 1)..<next].contains { row in
            added.contains(row) && ["• ", "● ", "⎿", "✔ ", "✓ "].contains(where: row.hasPrefix)
        }
        return responded ? .confirmed : .pending
    }
}
