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
        private let clip: CommandClip?
        var hasClippedCommand: Bool { clip != nil }

        init?(dialog: [String], indents: [Int], choices: [Int], footer: Int, selectedWidth: Int) {
            guard choices.count == 2, let first = choices.first, choices[1] == first + 1,
                  dialog[first] == "› 1. Yes, proceed (y)", dialog[first + 1].hasPrefix("2. Yes,"),
                  footer > first + 2,
                  dialog[footer...].joined(separator: " ") == "Press enter to confirm or esc to cancel",
                  !dialog.contains(where: { $0.contains("```") }),
                  let marker = dialog[..<first].firstIndex(where: { $0.hasPrefix("$ ") }),
                  dialog[..<marker].contains("Environment: local") else { return nil }

            var body = Array(dialog[marker..<first])
            body[0].removeFirst(2)
            if let last = body.last, last.hasPrefix("[… "), last.hasSuffix(" view all") {
                // The selected row is painted across the entire viewport. Codex
                // reserves two columns at each edge for the command panel.
                guard footer == first + 3, body.count >= 3, indents[first - 1] == 2,
                      let parsed = CommandClip(marker: last, header: dialog[..<marker],
                          width: selectedWidth - 4, visibleCount: body.count - 1) else { return nil }
                clip = parsed
                body.removeLast()
            } else {
                clip = nil
            }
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

        private func remainder(after rows: [String], in text: String) -> Substring? {
            var remaining = text[...]
            for (index, row) in rows.enumerated() {
                if index > 0 { remaining = remaining.drop(while: { $0 == " " }) }
                guard remaining.hasPrefix(row) else { return nil }
                remaining = remaining.dropFirst(row.count)
            }
            return remaining
        }

        func matchesReason(_ reason: String?) -> Bool {
            guard let clip else { return true }
            guard let reason, !reason.isEmpty, !reason.contains(where: { $0.isNewline }) else { return false }
            return remainder(after: clip.reasonRows, in: "Reason: " + reason)?.isEmpty == true
        }

        /// Compare the server command verbatim, allowing only visual wrapping.
        func matches(_ command: String) -> Bool {
            guard !command.contains(where: { $0.isNewline }) else { return false }
            if let clip {
                guard !hasScrollIndicator, clip.matches(command, visible: commandRows) else { return false }
            } else {
                guard remainder(after: commandRows, in: command)?.isEmpty == true else { return false }
            }
            // Without an indicator require proof of overflow: the visible
            // repeated command must be a strict prefix of the verified one.
            let label = Self.scope + command
            if !hasScrollIndicator { return remainder(after: scopeRows, in: label)?.isEmpty == false }
            return remainder(after: scopeRows, in: label + "` (p)") != nil
        }

        /// The "view all" count includes the heading, environment and reason.
        /// It is neither a count of missing rows nor a shell newline count.
        private struct CommandClip: Equatable, Sendable {
            let width: Int
            let commandHeight: Int
            let reasonRows: [String]

            init?(marker: String, header: ArraySlice<String>, width: Int, visibleCount: Int) {
                let prefix = "[… ", suffix = " lines] ⌃a view all"
                guard marker.hasPrefix(prefix), marker.hasSuffix(suffix),
                      let total = Int(marker.dropFirst(prefix.count).dropLast(suffix.count)),
                      marker == prefix + String(total) + suffix, total > header.count + visibleCount,
                      header.count >= 6, header[0] == "Would you like to run the following command?",
                      width >= header[0].count, header[1].isEmpty, header[2] == "Environment: local",
                      header[3].isEmpty, header[4].hasPrefix("Reason: "), header.last == "" else { return nil }
                self.width = width
                commandHeight = total - header.count
                reasonRows = Array(header.dropFirst(4).dropLast())
                guard reasonRows.allSatisfy({ !$0.isEmpty }) else { return nil }
            }

            // Reflow the *complete* single-line server argument. Codex moves a
            // word to the next row before breaking a token wider than the panel.
            func matches(_ command: String, visible: [String]) -> Bool {
                let text = "$ " + command
                var row = "", used = 0, count = 0, spaces = 0
                func finish() -> Bool {
                    if count < visible.count {
                        let expected = count == 0 ? "$ " + visible[count] : visible[count]
                        guard row == expected else { return false }
                    }
                    row = ""
                    used = 0
                    count += 1
                    return count <= commandHeight
                }
                for word in text.split(separator: " ", omittingEmptySubsequences: false) {
                    if word.isEmpty { spaces += 1; continue }
                    var cells = 0
                    for scalar in word.unicodeScalars {
                        let columns = wcwidth(Int32(scalar.value))
                        guard columns > 0 else { return false }
                        cells += Int(columns)
                    }
                    if used > 0 && used + spaces + cells > width {
                        guard finish() else { return false }
                        spaces = 0
                    }
                    row += String(repeating: " ", count: spaces)
                    used += spaces
                    for scalar in word.unicodeScalars {
                        let columns = Int(wcwidth(Int32(scalar.value)))
                        if used + columns > width, !finish() { return false }
                        row.unicodeScalars.append(scalar)
                        used += columns
                    }
                    spaces = 1
                }
                return used > 0 && finish() && count == commandHeight
            }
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
