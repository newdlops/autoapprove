import Foundation

/// Read the model label only in the CLI's own status area. Never use a
/// terminal label as a conversation identity or as a launch argument.
enum TerminalModelDisplay {
    private static let efforts: Set<String> = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
    private static let families: Set<String> = ["opus", "sonnet", "haiku", "fable"]

    private static func version(_ text: Substring) -> String? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), parts.allSatisfy({
            (1...3).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isNumber }
        }) else { return nil }
        return parts.joined(separator: "-")
    }

    static func claudeID(_ label: String) -> String? {
        var words = label.lowercased().split(separator: " ")[...]
        if words.first == "claude" { words = words.dropFirst() }
        if words.suffix(2) == ["(1m", "context)"] { words = words.dropLast(2) }
        guard words.count == 2, let family = words.first, families.contains(String(family)),
              let number = words.last.flatMap(version) else { return nil }
        return "claude-\(family)-\(number)"
    }

    static func agyID(_ label: String) -> String? {
        let name = label.lowercased()
        switch name {
        case "orchestrator (neon)": return "gemini-pro-orchestrator-neon"
        case "orchestrator (carbon)": return "gemini-pro-orchestrator"
        case "orchestrator (argon)": return "gemini-pro-orchestrator-argon"
        default: break
        }
        guard let suffix = name.range(of: " (", options: .backwards), name.hasSuffix(")") else { return nil }
        let effort = String(name[suffix.upperBound...].dropLast())
        guard efforts.contains(effort) else { return nil }
        let base = String(name[..<suffix.lowerBound])
        if base.hasPrefix("claude "), let id = claudeID(base) { return id + "-" + effort }
        // agy 1.6 omits the generation in its catalog and status line.
        switch base {
        case "gemini neon", "gemini carbon", "gemini hydrogen":
            return "gemini-4-" + base.dropFirst("gemini ".count) + "-" + effort
        case "gemini helium": return "gemini-helium-" + effort
        default: break
        }
        let words = base.split(separator: " ")
        guard words.count == 3, words[0] == "gemini", let number = version(words[1]),
              ["neon", "carbon", "hydrogen", "pro", "flash"].contains(words[2]) else { return nil }
        return "gemini-\(number)-\(words[2])-\(effort)"
    }

    static func agyEffort(_ id: String) -> String? {
        guard id.hasPrefix("gemini-") || id.hasPrefix("claude-"),
              let suffix = id.split(separator: "-").last.map(String.init), efforts.contains(suffix) else { return nil }
        return suffix
    }

    private static func footer(_ lines: [String], prompt: Character) -> ArraySlice<String> {
        let tail = lines.suffix(12)
        guard let marker = tail.lastIndex(where: { $0.first == prompt }),
              let rule = tail[(marker + 1)...].firstIndex(where: {
                  $0.hasPrefix("───") && $0.allSatisfy { $0 == "─" || $0 == " " }
              }) else { return [] }
        return tail[(rule + 1)...]
    }

    static func agy(_ lines: [String], at date: Date) -> SessionGroupModelSettings? {
        let rows = footer(lines, prompt: ">")
        guard let first = rows.first, first.utf8.count <= 2048 else { return nil }
        let line = first.contains("Ctx ") ? first : rows.prefix(2).joined()
        let fields = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count >= 3, !fields[1].isEmpty, fields[2].hasPrefix("Ctx "),
              let id = agyID(fields[0]) else { return nil }
        return .init(model: id, reasoningEffort: agyEffort(id), source: "agy_terminal_footer", recordedAt: date)
    }

    static func claude(_ lines: [String], at date: Date) -> SessionGroupModelSettings? {
        let banner = claudeBanner(lines, at: date)
        let rows = footer(lines, prompt: "❯")
        for line in rows.reversed() where line.contains("|") && line.utf8.count <= 2048 {
            let fields = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            let label: String
            if let ctx = fields.firstIndex(where: { $0.hasPrefix("ctx ") }) {
                guard ctx >= 2, let percent = fields[ctx].split(separator: " ").dropFirst().first,
                      percent.hasSuffix("%"), let usage = Int(percent.dropLast()), (0...100).contains(usage) else { continue }
                label = fields[ctx - 1]
            } else {
                guard fields.count == 3, !fields[0].isEmpty, !fields[1].isEmpty,
                      rows.last?.hasPrefix("⏵⏵") == true || rows.last?.contains("? for shortcuts") == true else { continue }
                label = fields[2]
            }
            guard let id = claudeID(label) else { continue }
            return .init(model: id, reasoningEffort: banner?.model == id ? banner?.reasoningEffort : nil,
                         source: "claude_terminal_footer", recordedAt: date)
        }
        return banner
    }

    private static func claudeBanner(_ lines: [String], at date: Date) -> SessionGroupModelSettings? {
        guard let index = lines.prefix(5).firstIndex(where: { $0.contains("Claude Code v") }),
              !lines[...index].contains(where: { $0.first == "❯" || $0.contains("```") }) else { return nil }
        for line in lines.dropFirst(index + 1).prefix(4) {
            if line.first == "❯" { break }
            guard let end = line.range(of: " · ") else { continue }
            let words = line[..<end.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " ▐▛▜▟▙▌▘▝")).split(separator: " ")
            guard words.count == 5, ["with", "at"].contains(words[2]), words[4] == "effort",
                  efforts.contains(String(words[3])), let id = claudeID(words.prefix(2).joined(separator: " ")) else { continue }
            return .init(model: id, reasoningEffort: String(words[3]), source: "claude_terminal_banner", recordedAt: date)
        }
        return nil
    }
}
