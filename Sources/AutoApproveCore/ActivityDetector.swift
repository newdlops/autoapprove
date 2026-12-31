import Foundation

private enum ActivityPattern {
    static let interruptHint = try! NSRegularExpression(pattern: #"(?i)(?:esc|ctrl\+c) to (?:interrupt|stop)|tab to queue"#)
    static let backgroundActivity = try! NSRegularExpression(pattern: #"(?i)\b[1-9][0-9]* (?:background (?:tasks?|terminals?|processes?|monitors?)|running tasks?)\b|running in (?:the )?background"#)
    // The terminal drops spaces at physical row boundaries. Only the suffix
    // after the model/path/state fields is matched with whitespace elided.
    static let reflowedCodexUsage: NSRegularExpression = {
        let usage = #"(?:Context|weekly|5h)(?:100|[0-9]{1,2})%(?:left|used)"#
        let total = #"[0-9]+(?:\.[0-9]+)?[KMB]?(?:in|out)"#
        let field = #"(?:Main|Fast|Ultrafast|\[[\p{L}\p{N}_.-]{1,64}\])"#
        let hints = #"(?:·?(?:←foragents·)?\?forshortcuts)?(?:·?⚠[1-9][0-9]{0,2}warnings?·f2toview)?"#
        return try! NSRegularExpression(pattern: "^" + usage + "(?:·?(?:" + total + "|" + usage + "|" + field + ")){0,16}" + hints + "$", options: .caseInsensitive)
    }()
    static let reflowedCodexHints = try! NSRegularExpression(pattern: #"^(?:←foragents·)?\?forshortcuts(?:·?⚠[1-9][0-9]{0,2}warnings?·f2toview)?$"#)
    static let shortcutHint = try! NSRegularExpression(pattern: #"\?\s*for shortcuts|shift\+tab to cycle"#)
    static let contextFooter = try! NSRegularExpression(pattern: #"[0-9]{1,3}% (?:context )?left|^[^·]+ · [~/]"#)
    static let numberedPrompt = try! NSRegularExpression(pattern: #"^[0-9]+\."#)
    static let codexPlaceholder = try! NSRegularExpression(pattern: #"^(?:Ask Codex to do anything|Ask anything|Explain this codebase|Summarize recent commits|Find and fix a bug in @filename|Write tests for @filename|Improve documentation in @filename|Implement \{feature\}|Use /skills to list available skills)$"#)
    static let claudePlaceholder = try! NSRegularExpression(pattern: #"^Try [\"“].+[\"”]$"#)
    static let reviewQueue = try! NSRegularExpression(pattern: #"(?i)\b1\s*(?:t\s*o\s*)?r\s*e\s*v\s*i\s*e\s*w\s*·\s*2\s*(?:t\s*o\s*)?s\s*e\s*n\s*d\s*·\s*0\s*(?:t\s*o\s*)?d\s*i\s*s\s*m\s*i\s*s\s*s\b"#)
    static let managedShells = try! NSRegularExpression(pattern: #"^(?:⏵⏵ [^·]{1,40} · )?[0-9]{1,4} shells? · (?:← [0-9]{1,4} agents? · )?↓ to manage$"#)
    static let remainingShells = try! NSRegularExpression(pattern: #"(?i)^(?:[✻✶✽✢✳] [^·]{1,64} · )?[•●·⏵▶↳\s]*[0-9]{1,4} shells? still running\.?(?:\s*·\s*[^·]{1,64})?$"#)
    static let backgroundTasks = try! NSRegularExpression(pattern: #"(?i)^[•·⏵▶↳\s]*[0-9]+ (?:background (?:tasks?|terminals?|processes?|monitors?)|running tasks?)\b"#)
    static let autoMode = try! NSRegularExpression(pattern: #"^⏵⏵ auto mode on · (?:[1-9][0-9]{0,2} shells?(?: · [1-9][0-9]{0,2} feedback drafts?)?|[1-9][0-9]{0,2} feedback drafts?)$"#)
    static let compactShellCount = try! NSRegularExpression(pattern: #" · [1-9][0-9]{0,2} shells?(?: ·|$)"#)
    static let usageSummary = try! NSRegularExpression(pattern: #"^[^|\r\n]{1,200}\|[^|\r\n]{1,200}\|\s*[A-Z][A-Za-z]{1,32} [0-9]+(?:\.[0-9]+){0,2}(?:\s*\|\s*ctx (?:100|[0-9]{1,2})%(?:\s*\|\s*(?:5h (?:100|[0-9]{1,2})%\s+)?7d (?:100|[0-9]{1,2})%)?)?\s*$"#)
    static let warnings = try! NSRegularExpression(pattern: #"^⚠\s*[1-9][0-9]{0,2} warnings? · f2 to view$"#)
    static let compactAgentWarning = try! NSRegularExpression(pattern: #"^← for agents\s+⚠\s*[1-9][0-9]{0,2}(?: warnings? · f2 to view| · f2)$"#)
    static let contextUsage = try! NSRegularExpression(pattern: #"(?i)^(?:Context|weekly|5h) [0-9]{1,3}% (?:left|used)\b"#)
    static let backgroundCount = try! NSRegularExpression(pattern: #"(?i)\b\d{1,4}(?= (?:background (?:tasks?|terminals?|processes?|monitors?)|running tasks?|shells?)\b)"#)
}


struct CodexComposerStatusLine {
    let model: String
    let effort: String
    let speed: String?
    let status: String?

    init?(_ line: String) {
        let parts = line.components(separatedBy: " · ")
        guard parts.count >= 2, parts[1].hasPrefix("~/") || parts[1].hasPrefix("/") || parts[1] == "~" else { return nil }
        var words = parts[0].lowercased().split(separator: " ").map(String.init)
        // Recent Codex footers render the model family as a separate word.
        if (3...4).contains(words.count), ["astra", "sol"].contains(words[1]),
           words[0].range(of: #"^gpt-[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil {
            words.replaceSubrange(0...1, with: [words[0] + "-" + words[1]])
        }
        guard (2...3).contains(words.count), words[0].count <= 256,
              words[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.:/+".contains($0)) }),
              ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].contains(words[1]) else { return nil }
        model = words[0]
        effort = words[1]
        speed = words.count == 3 ? (words[2] == "fast" ? "priority" : words[2]) : nil
        if let speed, CodexProcessingSpeed(rawValue: speed) == nil { return nil }
        // The optional branch sits before the state. A branch named "Working" alone is not a state.
        status = [2, 3].first(where: { index in
            parts.count > index + 1 && ["Working", "Ready", "Waiting"].contains(parts[index]) &&
                ActivityPattern.contextUsage.matchesScreenText(parts[index + 1])
        }).map { parts[$0] }
    }
}

public struct ActivityObservation: Equatable, Sendable {
    public let phase: SessionPhase
    public let detail: String
    public var monitoring = false
}

/// Screen inference is deliberately limited to a visible composer and known CLI hints.
/// Silence, a motionless spinner, and low CPU usage are not completion signals.
public enum ActivityDetector {
    public static func detect(_ screen: String, agent: AgentKind) -> ActivityObservation {
        detect(screen, agent: agent, permissionPrompt: { PromptDetector.detect(screen, agent: agent) != nil })
    }

    /// Idle confirmation depends on the same visible tail as the activity
    /// detector. Hashing a multi-megabyte scrollback on each unchanged prompt
    /// adds work without changing the readiness decision.
    static func readinessFingerprint(_ screen: String) -> String {
        readinessFingerprint(tail: nonemptyTail(screen))
    }

    static func readinessFingerprint(tail: [String]) -> String {
        PromptDetector.fingerprint(tail.joined(separator: "\n"))
    }

    /// An already-analyzed frame can share its permission result without changing detection order.
    static func detect(_ screen: String, agent: AgentKind, permissionPrompt: () -> Bool) -> ActivityObservation {
        let tail = agent == .shell ? [] : nonemptyTail(screen)
        return detect(screen, agent: agent, preparedTail: tail, permissionPrompt: permissionPrompt)
    }

    /// Reuse the visible rows when an analysis also needs the readiness fingerprint.
    static func detect(_ screen: String, agent: AgentKind, preparedTail tail: [String],
                       permissionPrompt: () -> Bool) -> ActivityObservation {
        let unknown = ActivityObservation(phase: .unknown, detail: "현재 화면에서 작업 중인지 입력 대기 중인지 확인하지 못했습니다.")
        guard agent != .agy, agent != .shell, !tail.isEmpty else { return unknown }
        let bottom = tail.suffix(8).joined(separator: "\n")
        if ActivityPattern.interruptHint.matchesScreenText(bottom) {
            return ActivityObservation(phase: .working, detail: "CLI 화면에 실행 중인 작업 또는 중단 안내가 표시되어 있습니다.")
        }
        if permissionPrompt() {
            return ActivityObservation(phase: .approval, detail: "실행 권한에 대한 응답을 기다리고 있습니다.")
        }
        if agent == .codex, bottom.contains("Giving this request a little extra thought"), !bottom.contains("```") {
            let dialog=bottom.components(separatedBy:.whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator:" ")
            let message="1. Dismiss and keep waiting 2. Learn more No action is required. Codex will keep waiting, and this menu will close when the response is ready."
            if ["›","»"].contains(where: { dialog.hasSuffix("Giving this request a little extra thought \($0) "+message) }) {
                return ActivityObservation(phase:.working,detail:"Codex가 서버 응답을 기다리고 있습니다. 응답이 준비되면 작업을 계속합니다.")
            }
        }
        let compact = agent == .claude ? compactClaudeFooter(tail) : nil
        let background = compact?.monitoring == true || tail.suffix(5).contains(where: isRemainingShellHint) || (agent == .claude && tail.suffix(5).contains(where: isManagedShellFooter)) || ActivityPattern.backgroundActivity.matchesScreenText(bottom)
        let unresolved = background ? ActivityObservation(phase: .working, detail: "백그라운드 작업이 보이지만 다음 지시를 받을 준비가 됐는지 아직 확인하지 못했습니다.") : unknown
        let glyphs = agent == .claude ? "❯" : "›»"
        guard let index = tail.lastIndex(where: { line in line.first.map { glyphs.contains($0) } == true }) else { return unresolved }
        let codexPrompt = agent == .codex ? codexComposer(tail, at: index) : nil
        let prompt = codexPrompt?.text ?? String(tail[index].dropFirst()).trimmingCharacters(in: .whitespaces)
        // The CLI replaces its shortcut hint with activity counts when space is
        // tight. Rejoin only this fixed suffix, never freeform project/body rows.
        let footer = compact.map { value in
            value.start > index ? Array(tail[(index+1)..<value.start])+[value.text] : Array(tail.dropFirst(index+1))
        } ?? Array(tail.dropFirst((codexPrompt?.lastRow ?? index) + 1))
        let codexFooter = agent == .codex ? footer.first.flatMap(CodexComposerStatusLine.init) : nil
        let reflow = agent == .codex ? reflowedCodexFooter(footer) : nil
        let codexState = reflow ?? codexFooter?.status
        if codexState == "Working" {
            return ActivityObservation(phase: .working, detail: "Codex 상태줄에 작업 중으로 표시되어 있습니다.")
        }
        if codexState == "Waiting" { return unresolved }
        let isHint: (String) -> Bool = { line in
            ActivityPattern.shortcutHint.matchesScreenText(line)
                || isRemainingShellHint(line) || (agent == .claude && (isCompactClaudeFooter(line) || isManagedShellFooter(line)))
                || (agent == .codex && ActivityPattern.contextFooter.matchesScreenText(line))
        }
        let isDecoration: (String) -> Bool = { isHint($0) || isBackgroundHint($0) || $0.allSatisfy { "─━╌- ".contains($0) } }
        guard !footer.isEmpty, footer.count <= 10, !tail.suffix(max(8, footer.count + 2)).contains(where: { $0.contains("```") }) else { return unresolved }
        let knownFooter = reflow != nil || (footer.count <= 6 && footer.contains(where: isHint) &&
            (footer.allSatisfy { isDecoration($0) || isStatusFooter($0, agent: agent) }
                || (agent == .claude && isWrappedClaudeStatusFooter(footer, decoration: isDecoration))
                || (agent == .codex && CodexResumeCheck.goalStalled(tail))))
        guard knownFooter else { return unresolved }
        // Option menus and questions also use prompt glyphs; they are never idle composers.
        if ActivityPattern.numberedPrompt.matchesScreenText(prompt) { return unknown }
        guard prompt.isEmpty || isPlaceholder(prompt, agent: agent) else {
            return ActivityObservation(phase: .input, detail: "CLI 입력창에 내용이 있습니다. 터미널에서 확인해주세요.")
        }
        // The card's numeric shortcuts own an empty composer. Terminal reflow
        // can split even a label's letters; tolerate whitespace only inside this
        // fixed negative guard, never in command identities or arbitrary text.
        // A real draft disables these shortcuts and keeps the input phase above.
        if compact != nil, ActivityPattern.reviewQueue.matchesScreenText(tail.joined(separator:" ")) {return unknown}
        return ActivityObservation(phase: .idle,
            detail: background ? "다음 지시를 받을 수 있습니다. 백그라운드 작업이 남아 있어 모니터링 중으로 표시합니다." : "CLI의 입력 대기 화면을 반복 확인했습니다. 새 지시를 기다리고 있습니다.",
            monitoring: background)
    }

    static func isPlaceholder(_ text: String, agent: AgentKind) -> Bool {
        switch agent {
        case .codex: return ActivityPattern.codexPlaceholder.matchesScreenText(text)
        case .claude: return ActivityPattern.claudePlaceholder.matchesScreenText(text)
        default: return false
        }
    }

    /// Join two physical rows only when the entire result is a known prompt.
    static func codexComposer(_ rows: [String], at index: Int) -> (text: String, lastRow: Int) {
        let text = String(rows[index].dropFirst()).trimmingCharacters(in: .whitespaces)
        if !text.isEmpty, text.utf16.count < 64, index + 1 < rows.count, rows[index + 1].utf16.count < 64 {
            let next = rows[index + 1]
            for candidate in [text + next, text + " " + next] where isPlaceholder(candidate, agent: .codex) {
                return (candidate, index + 1)
            }
        }
        return (text, index)
    }

    private static func reflowedCodexFooter(_ rows: [String]) -> String? {
        guard (2...10).contains(rows.count), let first = rows.first,
              rows.allSatisfy({ $0.utf16.count <= 512 }), rows.reduce(0, { $0 + $1.utf16.count }) <= 1400 else { return nil }
        if first.hasPrefix("?") || first.hasPrefix("←") {
            return ActivityPattern.reflowedCodexHints.matchesScreenText(rows.joined().filter { !$0.isWhitespace }) ? "Ready" : nil
        }
        // Require the first physical row to establish the model and directory.
        // Free-form body or branch lines cannot supply a missing header.
        guard CodexComposerStatusLine(first) != nil else { return nil }
        let columns = rows.joined().split(separator: "·", omittingEmptySubsequences: false)
        for index in [2, 3] where index + 1 < columns.count {
            let state = columns[index].trimmingCharacters(in: .whitespaces)
            guard ["Working", "Ready", "Waiting"].contains(state) else { continue }
            let data = columns[(index + 1)...].joined(separator: "·").filter { !$0.isWhitespace }
            if ActivityPattern.reflowedCodexUsage.matchesScreenText(data) { return state }
        }
        return nil
    }

    package static func backgroundCount(_ screen:String,agent:AgentKind) -> Int? {
        let rows = nonemptyTail(screen)
        let glyphs = agent == .codex ? "›»" : agent == .agy ? ">" : "❯"
        guard let marker = rows.lastIndex(where: { $0.first.map { glyphs.contains($0) } == true }),
              rows.count-marker <= 10 else { return nil }
        let footer = Array(rows.dropFirst(marker+1))
        var lines = footer
        if agent == .claude {
            let before = rows[..<marker].reversed().drop(while: { $0.allSatisfy { "─━╌ ".contains($0) } })
            if let line = before.first, isRemainingShellHint(line) { lines.append(line) }
        }
        if let compact = compactClaudeFooter(footer) { lines.append(compact.text) }
        for line in lines where isBackgroundHint(line) || isCompactClaudeFooter(line) || (agent == .claude && isManagedShellFooter(line)) {
            if let range = ActivityPattern.backgroundCount.screenRange(in: line) { return Int(line[range]) }
        }
        return nil
    }

    private static func isManagedShellFooter(_ line: String) -> Bool {
        ActivityPattern.managedShells.matchesScreenText(line)
    }

    private static func isRemainingShellHint(_ line: String) -> Bool {
        ActivityPattern.remainingShells.matchesScreenText(line)
    }

    private static func isBackgroundHint(_ line: String) -> Bool {
        isRemainingShellHint(line) || ActivityPattern.backgroundTasks.matchesScreenText(line)
    }

    private static func isCompactClaudeFooter(_ line:String) -> Bool {
        ActivityPattern.autoMode.matchesScreenText(line)
    }

    /// At most three short rows and seven fixed-grammar candidates. A missing
    /// suffix, unknown item, or unrelated row cannot be discarded as decoration.
    private static func compactClaudeFooter(_ lines:[String]) -> (start:Int,text:String,monitoring:Bool)? {
        for start in max(0,lines.count-3)..<lines.count where lines[start].hasPrefix("⏵⏵ auto mode on ·") {
            let rows=Array(lines[start...])
            guard rows.allSatisfy({$0.utf16.count<=128}),rows.reduce(0,{$0+$1.utf16.count})<=256 else {continue}
            var candidates=[rows[0]]
            for row in rows.dropFirst() {candidates=candidates.flatMap {[$0+row,$0+" "+row]}}
            if let text=candidates.first(where:isCompactClaudeFooter) {
                return (start,text,ActivityPattern.compactShellCount.matchesScreenText(text))
            }
        }
        return nil
    }

    /// Restore wrapped structured model/usage fields only after both freeform
    /// fields are complete. Never join across a hint/rule or rewrite the screen
    /// used for permissions; freeform continuations remain unverified.
    private static func isWrappedClaudeStatusFooter(_ footer:[String],decoration:(String)->Bool) -> Bool {
        let indices=footer.indices.filter { !decoration(footer[$0]) }
        guard (2...4).contains(indices.count),let first=indices.first,let last=indices.last,
              last-first+1==indices.count else {return false}
        let rows=Array(footer[first...last])
        // A question between branch fragments is indistinguishable from a hard
        // line break in plain text. Do not concatenate those freeform fields.
        guard rows.allSatisfy({$0.utf16.count<=512}),rows.reduce(0,{$0+$1.utf16.count})<=1024,
              rows[0].filter({$0=="|"}).count>=2 else {return false}
        // At most eight bounded candidates; trimmed rows may have lost a space.
        var candidates=[rows[0]]
        for row in rows.dropFirst() {candidates=candidates.flatMap {[$0+row,$0+" "+row]}}
        return candidates.contains {isStatusFooter($0,agent:.claude)}
    }

    /// A user status line can sit between the composer and the CLI's own hint.
    /// These supplemental rows never establish a ready composer on their own.
    private static func isStatusFooter(_ line: String, agent: AgentKind) -> Bool {
        switch agent {
        case .claude:
            guard line.contains("|") else { return false }
            // Usage metadata can be absent, or show both five-hour and weekly
            // quotas. It remains supplemental to a visible composer and hint.
            return ActivityPattern.usageSummary.matchesScreenText(line)
        case .codex:
            // Narrow Codex windows drop "? for shortcuts" when a warning
            // occupies that row. An independent status hint is still required.
            if line.hasPrefix("←") { return ActivityPattern.compactAgentWarning.matchesScreenText(line) }
            return line.hasPrefix("⚠") && ActivityPattern.warnings.matchesScreenText(line)
        case .agy, .shell: return false
        }
    }

    /// Only the last 18 nonempty rows participate. Walk backwards to avoid splitting
    /// ignored scrollback. Small frames keep the cheaper whole-split path; storage
    /// metadata selects it without first converting a large Foundation string to UTF-8.
    static func nonemptyTail(_ screen: String) -> [String] {
        let small = screen.isContiguousUTF8 ? screen.utf8.count <= 4096 : screen.utf16.count <= 2048
        if small {
            return Array(screen.components(separatedBy: .newlines).reversed().lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(18).reversed())
        }
        let scalars = screen.unicodeScalars, newlines = CharacterSet.newlines
        var position = scalars.endIndex, end = position, rows: [String] = []
        rows.reserveCapacity(18)
        while position != scalars.startIndex {
            let previous = scalars.index(before: position)
            if newlines.contains(scalars[previous]) {
                let row = String(scalars[position..<end]).trimmingCharacters(in: .whitespaces)
                if !row.isEmpty {
                    rows.append(row)
                    if rows.count == 18 { return Array(rows.reversed()) }
                }
                end = previous
            }
            position = previous
        }
        let row = String(scalars[..<end]).trimmingCharacters(in: .whitespaces)
        if !row.isEmpty { rows.append(row) }
        return Array(rows.reversed())
    }

}

public struct ActivityTracker {
    private var candidate: (fingerprint: String, generation: String, since: Date)?
    public init() {}

    public mutating func observe(_ screen: String, agent: AgentKind, generation: String, at now: Date = Date()) -> ActivityObservation {
        let tail = agent == .shell ? [] : ActivityDetector.nonemptyTail(screen)
        let observation = ActivityDetector.detect(screen, agent: agent, preparedTail: tail) {
            PromptDetector.detect(screen, agent: agent) != nil
        }
        return observe(observation, fingerprint: ActivityDetector.readinessFingerprint(tail: tail), agent: agent, generation: generation, at: now)
    }

    /// Time and generation are checked on every observation, even when parsing is reused.
    mutating func observe(_ observation: ActivityObservation, fingerprint: @autoclosure () -> String, agent: AgentKind, generation: String, at now: Date) -> ActivityObservation {
        guard observation.phase == .idle else { candidate = nil; return observation }
        // Background output may keep changing while the ready composer stays usable.
        // Consecutive idle observations still require the same CLI generation.
        let fingerprint = observation.monitoring ? "monitoring:\(agent.rawValue)" : fingerprint()
        if let candidate, candidate.fingerprint == fingerprint, candidate.generation == generation {
            if now.timeIntervalSince(candidate.since) >= 2 { return observation }
        } else {
            candidate = (fingerprint, generation, now)
        }
        return ActivityObservation(phase: .unknown, detail: "입력 대기 화면이 유지되는지 확인하고 있습니다.")
    }
}
