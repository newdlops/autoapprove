import Foundation

/// Reads the command field of a Codex execution approval. The submitted shell
/// command and the approval identity retain their original line boundaries.
package enum CodexScreenCommand {
    private static let heading = "Wouldyouliketorunthefollowingcommand?"
    private static let selectedFirst = #"^[›❯»>]\s*1\.\s+"#
    private static let clippedRows = #"^\[(?:…|\.\.\.)\s+\d+\s+lines?\]"#

    /// A long repeated command can push Cancel below Codex's scrollable picker.
    /// This is evidence for a server lookup only, never a complete permission menu.
    struct ScrollingMenu: Equatable, Sendable {
        private static let scope = "Yes, and don't ask again for commands that start with `"
        private let commandRows: [String]
        private let scopeRows: [String]
        private let hasScrollIndicator: Bool

        init?(dialog: [String], indents: [Int], choices: [Int], footer: Int) {
            guard choices.count == 2, let first = choices.first, choices[1] == first + 1,
                  dialog[first] == "› 1. Yes, proceed (y)", dialog[first + 1].hasPrefix("2. Yes,"),
                  footer > first + 2,
                  dialog[footer...].joined(separator: " ") == "Press enter to confirm or esc to cancel",
                  !dialog.contains(where: { $0.contains("```") }),
                  let marker = dialog[..<first].firstIndex(where: { $0.hasPrefix("$ ") }),
                  dialog[..<marker].contains("Environment: local") else { return nil }

            var body = Array(dialog[marker..<first])
            body[0].removeFirst(2)
            while body.last == "" { body.removeLast() }
            guard !body.isEmpty, body.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("$ ") && $0 != "$"
                && $0.range(of: clippedRows, options: .regularExpression) == nil }) else { return nil }
            // With only three picker rows Codex omits the arrow. The row
            // immediately above the footer then still belongs to option 2.
            hasScrollIndicator = indents[footer - 1] == 0 && dialog[footer - 1].hasPrefix("↓")
            let end = hasScrollIndicator ? footer - 1 : footer
            var scope = [String(dialog[first + 1].dropFirst(3))]
            for index in (first + 2)..<end {
                guard indents[index] >= 5, !dialog[index].isEmpty else { return nil }
                scope.append(dialog[index])
            }
            if hasScrollIndicator {
                let last = dialog[footer - 1].dropFirst().trimmingCharacters(in: .whitespaces)
                if !last.isEmpty { scope.append(last) }
            } else {
                guard body.count > 1, scope.count > 1 else { return nil }
            }
            let visible = scope.joined(separator: " ")
            guard visible.hasPrefix(Self.scope), visible.count > Self.scope.count else { return nil }
            commandRows = body
            scopeRows = scope
        }

        /// Codex wraps at a word boundary or splits a long token. Do not collapse
        /// whitespace inside a row or infer any missing part of the command itself.
        func matches(_ command: String) -> Bool {
            guard !command.contains(where: { $0.isNewline }) else { return false }
            func remainder(after rows: [String], in text: String) -> Substring? {
                var remaining = text[...]
                for (index, row) in rows.enumerated() {
                    if index > 0 { remaining = remaining.drop(while: { $0 == " " }) }
                    guard remaining.hasPrefix(row) else { return nil }
                    remaining = remaining.dropFirst(row.count)
                }
                return remaining
            }
            guard remainder(after: commandRows, in: command)?.isEmpty == true else { return false }
            // Without an indicator require proof of overflow: the visible
            // repeated command must be a strict prefix of the verified one.
            let label = Self.scope + command
            if !hasScrollIndicator { return remainder(after: scopeRows, in: label)?.isEmpty == false }
            return remainder(after: scopeRows, in: label + "` (p)") != nil
        }
    }

    package enum Body {
        case other
        case incomplete
        case command(String, compactQuoteReading: String?, clippedAfter: [String], context: String)

        package func risk(cwd: String) -> SystemCommandRisk? {
            switch self {
            case .other: return nil
            case .incomplete: return SystemCommandRisk(.screenIncomplete, target: "Codex 실행 승인창", unresolved: true)
            case let .command(command, compact, clipped, context):
                let risk = SystemCommandRisk.detect(context + command, cwd: cwd, inspectOperands: true, verifiedCommand: command)
                if risk?.blocksAutomatically == true || (risk != nil && risk?.kind != .fileDeletion) { return risk }
                // A display omission can hide the rest of a deletion's arguments.
                // Probe only the last visible command before each omission. A
                // clipped read-only program is still assessed on its visible text.
                if clipped.contains(where: { SystemCommandRisk.detect($0 + " …", cwd: cwd)?.rule == .screenIncomplete }) {
                    return SystemCommandRisk(.screenIncomplete, target: "Codex 실행 승인창", unresolved: true)
                }
                // A narrow terminal can split a single quoted path inside a word.
                // If removing the visual break could expose a protected target,
                // a space inserted into that path must not authorize the request.
                if risk == nil, let compact, SystemCommandRisk.detect(compact, cwd: cwd) != nil {
                    return SystemCommandRisk(.screenIncomplete, target: "줄바꿈이 있는 인용 경로", unresolved: true)
                }
                return risk
            }
        }
    }

    package static func read(_ dialog: String) -> Body {
        let rows = PromptDetector.normalizedLines(dialog).map { $0.trimmingCharacters(in: .whitespaces) }
        var title = "", end = 0
        for row in rows.prefix(8) {
            title += row.filter { !$0.isWhitespace }
            guard heading.hasPrefix(title) else { return .other }
            end += 1
            if title == heading { break }
        }
        guard title == heading else { return .other }
        let menu = rows.lastIndex { $0.range(of: selectedFirst, options: .regularExpression) != nil } ?? rows.endIndex
        guard end <= menu else { return .incomplete }
        let content = rows[end..<menu]
        func isCommandMarker(_ row: String) -> Bool { row == "$" || row.hasPrefix("$ ") }
        guard let first = content.firstIndex(where: isCommandMarker),
              !rows[(first + 1)..<menu].contains(where: isCommandMarker) else { return .incomplete }
        let bodyStart: Int
        var current: String
        if rows[first] == "$" {
            // Codex can render the field marker on its own line.
            bodyStart = first + 1
            guard bodyStart < menu, !rows[bodyStart].isEmpty,
                  rows[bodyStart].range(of: clippedRows, options: .regularExpression) == nil else { return .incomplete }
            current = rows[bodyStart]
        } else {
            bodyStart = first
            current = String(rows[first].dropFirst(2))
        }
        var compact = current, joinsWithinQuotes = false
        var result: [String] = [], alternatives: [String] = [], clipped: [String] = []
        for row in rows[(bodyStart + 1)..<menu] {
            if row.hasPrefix("["), row.range(of: clippedRows, options: .regularExpression) != nil {
                clipped.append(current)
                result.append(current)
                alternatives.append(compact)
                current = ""
                compact = ""
            } else if !row.isEmpty && FileDeletionCommand.endsInOpenQuote(current) {
                current += " " + row
                compact += row
                joinsWithinQuotes = true
            } else if !row.isEmpty && FileDeletionCommand.endsWithOperandlessDeletion(current) {
                current += " " + row
                compact += " " + row
            } else {
                result.append(current)
                alternatives.append(compact)
                current = row
                compact = row
            }
        }
        result.append(current)
        let command = result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .incomplete }
        let context = rows[..<first].joined(separator: "\n") + "\n$ "
        if joinsWithinQuotes {
            alternatives.append(compact)
            return .command(command, compactQuoteReading: alternatives.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), clippedAfter: clipped, context: context)
        }
        return .command(command, compactQuoteReading: nil, clippedAfter: clipped, context: context)
    }

    package static func command(in dialog: String) -> String? {
        if case let .command(text, _, _, _) = read(dialog) { return text }
        return nil
    }
}
