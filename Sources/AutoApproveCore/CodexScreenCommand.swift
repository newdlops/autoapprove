import Foundation

/// Reads the command field of a Codex execution approval. The submitted shell
/// command and the approval identity retain their original line boundaries.
package enum CodexScreenCommand {
    private static let heading = "Wouldyouliketorunthefollowingcommand?"
    private static let selectedFirst = #"^[›❯»>]\s*1\.\s+"#
    private static let clippedRows = #"^\[(?:…|\.\.\.)\s+\d+\s+lines?\]"#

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
