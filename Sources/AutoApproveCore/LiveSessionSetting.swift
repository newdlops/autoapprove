import Foundation

/// Only single-argument, built-in settings commands. In agy a second argument
/// to /model would submit a prompt instead of changing the session model.
package enum LiveSessionSetting: Equatable, Sendable {
    case model(String), effort(String), fast(Bool)

    package var command: String {
        switch self {
        case .model(let id): return "/model " + id
        case .effort(let level): return "/effort " + level
        case .fast(let on): return on ? "/fast on" : "/fast off"
        }
    }

    var title: String {
        switch self {
        case .model: return "모델"
        case .effort: return "추론 수준"
        case .fast: return "처리 속도"
        }
    }

    /// Match the CLI's other mode hints only for a settings command. Keep the
    /// normal border, status line and single-line composer checks in force.
    package static func emptyAgyComposer(_ screen: String) -> Bool {
        if AgyComposerReadiness.isEmpty(screen) { return true }
        var rows = PromptDetector.normalizedLines(screen)
        guard let prompt = rows.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }) else { return false }
        switch rows[prompt].trimmingCharacters(in: .whitespaces) {
        case "> Plan mode: research & plan only (shift+tab to cycle)",
             "> Accept-edits mode: file edits auto-approved (shift+tab to cycle)":
            rows[prompt] = ">"
            return AgyComposerReadiness.isEmpty(rows.joined(separator: "\n"))
        default: return false
        }
    }

    package static func plan(_ settings: TerminalProfileExecutionSettings, agent: AgentKind,
                             choices: [SessionRestartModelChoice] = []) throws -> [Self] {
        guard [.claude, .agy].contains(agent), !settings.isEmpty else {
            throw AppError.message("변경할 세션과 설정을 선택해주세요.")
        }
        var options = settings
        options.serviceTier = nil
        _ = try options.validated(agent: agent.rawValue)
        var steps: [Self] = []
        if let model = options.model {
            if agent == .agy, let level = options.reasoningEffort,
               choices.contains(where: { $0.id == model }) {
                guard let old = TerminalModelDisplay.agyEffort(model) else {
                    throw AppError.message("선택한 모델에서는 추론 수준을 변경할 수 없습니다.")
                }
                let variant = String(model.dropLast(old.count)) + level
                guard choices.contains(where: { $0.id == variant }) else {
                    throw AppError.message("선택한 모델에서 지원하는 추론 수준을 선택해주세요.")
                }
                steps.append(.model(variant))
                options.reasoningEffort = nil
            } else { steps.append(.model(model)) }
        }
        if let effort = options.reasoningEffort { steps.append(.effort(effort)) }
        if let tier = settings.serviceTier {
            guard agent == .claude, ["default", "priority"].contains(tier) else {
                throw AppError.message("이 세션에서 지원하는 처리 속도를 선택해주세요.")
            }
            steps.append(.fast(tier == "priority"))
        }
        return steps
    }

    func accepts(_ input: RemoteTerminalInput, screen: String) -> Bool {
        switch input.kind {
        case .submit: return input.text == command && ClaudeComposerReadiness.acceptsSetting(screen)
        case .enter: return !input.isRelay && input.text.isEmpty && confirmsClaudeSwitch(screen)
        default: return false
        }
    }

    /// A cached conversation may prompt once after /model. Require the entire
    /// selected confirmation, including the same model in the cost notice.
    package func confirmsClaudeSwitch(_ screen: String) -> Bool {
        guard case .model(let requested) = self else { return false }
        let lines = DetectionLines(screen), suffix = lines.normalizedSuffix(48)
        let rows = suffix.rows.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = rows.lastIndex(of: "Switch model?"), header > 0,
              !lines.hasOpenCodeFence(beforeSuffixRow: header, in: suffix),
              let rule = rows[..<header].last(where: { !$0.isEmpty }), rule.count >= 5,
              rule.allSatisfy({ $0 == "▔" || $0 == "─" }) else { return false }
        let panel = rows.dropFirst(header + 1).joined().filter { !$0.isWhitespace }
        guard let choice = rows.dropFirst(header + 1).first(where: { $0.hasPrefix("❯ 1. Yes, switch to ") }) else { return false }
        let label = String(choice.dropFirst("❯ 1. Yes, switch to ".count))
        guard let id = TerminalModelDisplay.claudeID(label) else { return false }
        let alias = ["opus", "sonnet", "haiku", "fable"].contains(requested) && id.hasPrefix("claude-\(requested)-")
        let dated = requested.hasPrefix(id + "-") && requested.dropFirst(id.count).range(of: #"^-[0-9]{8}$"#, options: .regularExpression) != nil
        guard requested == id || alias || dated else { return false }
        let expected = """
        Your next response will be slower and use more tokens
        This conversation is cached for the current model. Switching to \(label) means the full history gets re-read.
        ❯ 1. Yes, switch to \(label)
        2. No, go back
        enter to confirm · esc to cancel
        """
        return panel == expected.filter { !$0.isWhitespace }
    }

    /// A write, an echoed command and a reappearing empty composer are all
    /// insufficient. Require a new result row or a transition in the agy footer.
    package func receipt(agent: AgentKind, before: String, after: String, at date: Date) throws -> SessionGroupModelSettings? {
        func rows(_ screen: String) -> [String] {
            PromptDetector.normalizedLines(String(screen.suffix(16_384))).map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
        }
        let previous = rows(before), current = rows(after)
        guard previous != current else { return nil }
        var counts = previous.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let added = current.filter { row in
            guard let count = counts[row], count > 0 else { return true }
            counts[row] = count - 1
            return false
        }
        let visible = SessionGroupModelSettings.terminalDisplay(after, agent: agent, at: date)
        // In a live turn Claude renders a transient, unprefixed result in the
        // status slot immediately above the composer instead of a ⎿ transcript.
        let status: String? = {
            guard agent == .claude, let prompt = current.lastIndex(of: "❯"), prompt >= 2,
                  ClaudeComposerReadiness.acceptsSetting(after),
                  current.dropFirst(prompt + 2).contains(where: { $0.contains("esc to interrupt") }) else { return nil }
            return current[prompt - 2]
        }()
        var value = SessionGroupModelSettings(model: nil, reasoningEffort: nil, source: "live_session_command", recordedAt: date)
        let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "⎿✓✔✗●•⚡ℹ️"))
        for row in added.reversed() {
            guard agent == .agy || row.hasPrefix("⎿") || row == status else { continue }
            let result = row.trimmingCharacters(in: trim).lowercased()
            if result.hasPrefix("invalid ") || result.hasPrefix("unrecognized command") || result.hasPrefix("unknown command") ||
               result.contains("model not changed") || result.contains("couldn't switch model") || result.hasPrefix("unable to validate model") ||
               result.contains("couldn't set effort") || result.hasPrefix("not applied:") ||
               result.hasPrefix("fast mode unavailable") || result.hasPrefix("fast mode is not available") ||
               result.hasPrefix("fast mode requires") || result.hasPrefix("fast mode has been disabled") ||
               (result.hasPrefix("model ") && result.contains("not found")) ||
               (result.contains("effort") && (result.contains(" has no ") || result.contains("not adjustable") || result.contains("not supported"))) {
                throw AppError.message("\(title) 변경을 CLI가 거절했습니다. 해당 탭의 안내를 확인해주세요.")
            }
            switch self {
            case .model(let requested):
                let prefixes = agent == .claude ? ["set model to "] : ["model set to ", "model already set to "]
                guard let prefix = prefixes.first(where: result.hasPrefix) else { continue }
                let label = String(result.dropFirst(prefix.count)).components(separatedBy: " and saved").first ?? ""
                let normalized = agent == .claude ? TerminalModelDisplay.claudeID(label) : TerminalModelDisplay.agyID(label)
                if label == requested.lowercased() { value.model = requested }
                else if let normalized, matches(normalized, requested: requested, agent: agent) { value.model = normalized }
                else { continue }
                value.reasoningEffort = agent == .agy ? value.model.flatMap(TerminalModelDisplay.agyEffort) : nil
                return value
            case .effort(let level):
                let prefixes = ["set effort level to ", "effort level set to ", "effort set to "]
                guard let prefix = prefixes.first(where: result.hasPrefix),
                      result.dropFirst(prefix.count).prefix(while: \.isLetter) == level else { continue }
                value.reasoningEffort = level
                if agent == .agy, visible?.reasoningEffort == level { value.model = visible?.model }
                return value
            case .fast(let on):
                let response = on ? "fast mode on" : "fast mode off"
                guard [response, "kept " + response].contains(where: {
                    result == $0 || result.hasPrefix($0 + " (") || result.hasPrefix($0 + " · ")
                }) else { continue }
                value.serviceTier = on ? "priority" : "default"
                return value
            }
        }
        guard agent == .agy, let visible else { return nil }
        let old = SessionGroupModelSettings.terminalDisplay(before, agent: agent, at: date)
        switch self {
        case .model(let id) where visible.model == id && old?.model != id:
            return visible
        case .effort(let level) where visible.reasoningEffort == level && old?.reasoningEffort != level:
            guard let prior = old?.model, let suffix = TerminalModelDisplay.agyEffort(prior),
                  visible.model == String(prior.dropLast(suffix.count)) + level else { return nil }
            return visible
        default: return nil
        }
    }

    private func matches(_ actual: String, requested: String, agent: AgentKind) -> Bool {
        if actual == requested { return true }
        guard agent == .claude else { return false }
        return actual.hasPrefix("claude-" + requested + "-") || requested.hasPrefix(actual + "-")
    }
}
