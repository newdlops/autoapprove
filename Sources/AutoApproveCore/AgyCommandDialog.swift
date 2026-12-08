import Foundation

/// Parsed 4-choice `Command` approval panel rendered by Antigravity CLI (verified on 1.5.22 and 1.5.25).
/// Detection alone never authorizes execution; callers must corroborate the live owning
/// conversation transcript and evaluate `SystemCommandRisk` on the full untruncated command.
package struct AgyParsedDialog: Equatable, Sendable {
    /// Logical command lines extracted from `Requesting permission for:`.
    /// Each element holds the first row (stripped of its 3-space indent) followed by any
    /// terminal-wrapped continuation rows belonging to that exact logical line.
    package let visibleLogicalLines: [[String]]
    /// Count from `⋯ (N lines hidden)` when rendered; `0` when all lines are visible.
    package let hiddenLineCount: Int
    /// Whether the panel uses the sandbox-bypass question (`Allow sandbox bypass for command execution?`).
    package let sandboxBypass: Bool
    /// Complete normalized screen from row 0 through the final `esc to cancel` row,
    /// ensuring pre-write validation detects context/fence changes anywhere above the panel.
    package let fullDialog: String
    /// Compact display summary shown before transcript corroboration supplies the full command.
    package let displaySummary: String
    /// Shared command prefix confirmed across option 2 (this conversation) and option 3 (persist).
    package let scope: String

    /// Reconstructs the visible single- or multi-line command joining wrapped segments with a space.
    package var visibleCommandText: String {
        visibleLogicalLines.map { $0.joined(separator: " ") }.joined(separator: "\n")
    }
}

package enum AgyCommandDialog {
    private static let maxScreenBytes = 512 * 1024
    private static let maxHiddenLines = 1_000_000
    private static let hiddenLinesPattern = try! NSRegularExpression(pattern: #"^⋯ \((\d{1,7}) lines? hidden\)$"#)
    private static let selectionPrefix = try! NSRegularExpression(pattern: #"^[›❯»>]"#)
    private static let numberedChoicePrefix = try! NSRegularExpression(pattern: #"^[1-9][0-9]?\.\s+"#)

    /// Convenience returning the visible command for a complete (non-truncated) 4-choice `Command` panel.
    package static func command(in screen: String) -> String? {
        guard let parsed = parse(screen), parsed.hiddenLineCount == 0 else { return nil }
        return parsed.visibleCommandText
    }

    package static func parse(_ screen: String) -> AgyParsedDialog? {
        // Fast negative filter: ordinary frames never contain the selected 1-time Yes option.
        guard screen.utf8.count <= maxScreenBytes,
              screen.contains("> 1. Yes, run command") else { return nil }
        let rawRows = PromptDetector.normalizedLines(screen)
        guard rawRows.count >= 12 else { return nil }
        // Preserve exact raw rows for full-screen pre-write validation, while tolerating
        // right-edge space padding emitted by Terminal.app / iTerm2 cells.
        let rows = rawRows.map(trimTrailingSpaces)

        // 1. Validate the final `esc to cancel` status line (must be the last non-empty row).
        guard let status = rows.last,
              status == "esc to cancel" || status.hasPrefix("esc to cancel  ") else { return nil }

        // 2. Locate the `↑/↓ Navigate` hint line(s) immediately above `esc to cancel`.
        var footerHintStart = rows.count - 2
        while footerHintStart > 0 && !rows[footerHintStart].trimmingCharacters(in: .whitespaces).isEmpty {
            footerHintStart -= 1
        }
        guard rows[footerHintStart].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let navStart = footerHintStart + 1
        let navEnd = rows.count - 1
        guard navEnd > navStart, navEnd - navStart <= 3 else { return nil }
        let navJoined = rows[navStart..<navEnd]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
        guard navJoined.hasPrefix("↑/↓ Navigate"),
              navJoined.contains("tab Amend"),
              navJoined.contains("ctrl+g edit/expand command") else { return nil }

        // 3. Locate option 1 (`> 1. Yes, run command`) within a bounded window above the footer blank line.
        let choicesEnd = footerHintStart
        let searchFloor = max(0, choicesEnd - 24)
        var choice1Index: Int?
        for idx in stride(from: choicesEnd - 1, through: searchFloor, by: -1) {
            if rows[idx] == "> 1. Yes, run command" {
                choice1Index = idx
                break
            }
        }
        guard let choice1 = choice1Index, choice1 >= 6 else { return nil }

        // Reject code fences anywhere from option 1 through the footer.
        guard !rows[choice1...].contains(where: { $0.contains("```") || $0.contains("~~~") }) else { return nil }

        // 4. Strictly validate all 4 options: cursor ONLY on option 1, conversation allow on 2,
        //    persistent allow with identical scope on 3, `4. No, cancel` on 4, no 5th option.
        guard choice1 + 3 < choicesEnd, rows[choice1 + 1].hasPrefix("  2. ") else { return nil }
        var choice3Index: Int?
        var choice4Index: Int?
        for idx in (choice1 + 1)..<choicesEnd {
            let line = rows[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !selectionPrefix.matchesScreenText(trimmed) else { return nil }
            if idx == choice1 + 1 { continue }
            if line.hasPrefix("  3. ") {
                guard choice3Index == nil, choice4Index == nil else { return nil }
                choice3Index = idx
            } else if line.hasPrefix("  4. ") {
                guard choice3Index != nil, choice4Index == nil else { return nil }
                choice4Index = idx
            } else {
                // Wrapped continuation lines of option 2 or 3 cannot begin a new numbered choice.
                guard choice4Index == nil, !numberedChoicePrefix.matchesScreenText(trimmed) else { return nil }
            }
        }
        guard let choice3 = choice3Index, let choice4 = choice4Index,
              choice4 == choicesEnd - 1,
              rows[choice4] == "  4. No, cancel" else { return nil }

        let option2 = rows[(choice1 + 1)..<choice3]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
        let option3 = rows[choice3..<choice4]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")

        guard let scope = extractSharedScope(
            option2: option2,
            option3: option3,
            convPrefix: "2. Yes, and always allow in this conversation for commands that start with '",
            convSuffix: "'",
            persistPrefix: "3. Yes, and always allow for commands that start with '"
        ) else { return nil }

        // 5. Positive allowlist of verified `Command` confirmation headings only.
        let questionIndex: Int
        let sandboxBypass: Bool
        if rows[choice1 - 1] == "Run this command?" {
            questionIndex = choice1 - 1
            sandboxBypass = false
        } else {
            // Sandbox bypass variant:
            //   🔓 Allow sandbox bypass for command execution?
            //   ⚠️ Confirm the command is safe to run outside of the sandbox ... (1-3 rows)
            //   <blank line>
            //   > 1. Yes, run command
            guard rows[choice1 - 1].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            var qIdx: Int?
            let warnFloor = max(2, choice1 - 6)
            for idx in stride(from: choice1 - 2, through: warnFloor, by: -1) {
                let row = rows[idx]
                if row == "🔓 Allow sandbox bypass for command execution?" ||
                   row == "Allow sandbox bypass for command execution?" {
                    qIdx = idx
                    break
                }
            }
            guard let found = qIdx, found + 1 <= choice1 - 2 else { return nil }
            let warnFirst = rows[found + 1]
            guard warnFirst.hasPrefix("⚠️ Confirm the command is safe to run outside of the sandbox") ||
                  warnFirst.hasPrefix("Confirm the command is safe to run outside of the sandbox") else { return nil }
            for wIdx in (found + 1)..<(choice1 - 1) {
                let trimmed = rows[wIdx].trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !selectionPrefix.matchesScreenText(trimmed) else { return nil }
            }
            questionIndex = found
            sandboxBypass = true
        }

        guard questionIndex >= 4, rows[questionIndex - 1].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        // 6. Locate the `Command` title and horizontal rule above the question (bounded window).
        let ruleFloor = max(1, questionIndex - 48)
        var ruleIndex: Int?
        for idx in stride(from: questionIndex - 2, through: ruleFloor, by: -1) {
            let row = rows[idx]
            if row.count >= 16 && row.allSatisfy({ $0 == "─" }) {
                ruleIndex = idx
                break
            }
        }
        guard let rule = ruleIndex, rule >= 1 else { return nil }
        let titleIndex = rule - 1
        guard rows[titleIndex] == "Command" else { return nil }

        // Reject code fences inside the panel itself or an unclosed CommonMark fence before `Command`.
        guard !rows[titleIndex..<choice1].contains(where: { $0.contains("```") || $0.contains("~~~") }),
              !hasOpenPrecedingFence(rows[..<titleIndex]) else { return nil }

        // Require the blank line separating the rule from `Requesting permission for:`.
        guard rule + 2 < questionIndex - 1,
              rows[rule + 1].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        let bodySlice = Array(rows[(rule + 2)..<(questionIndex - 1)])
        guard bodySlice.first == "Requesting permission for:", bodySlice.count >= 2 else { return nil }

        var commandRows = Array(bodySlice.dropFirst())
        if let reasonIdx = commandRows.lastIndex(where: { $0.hasPrefix("Reason:") }), reasonIdx >= 1 {
            commandRows = Array(commandRows[..<reasonIdx])
            while commandRows.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                commandRows.removeLast()
            }
        }

        var hiddenLineCount = 0
        if let last = commandRows.last {
            let trimmedLast = last.trimmingCharacters(in: .whitespaces)
            if let count = parseHiddenLineCount(trimmedLast) {
                hiddenLineCount = count
                commandRows.removeLast()
            } else if trimmedLast.contains("lines hidden") || trimmedLast.contains("line hidden") {
                // Fail closed on unparseable or out-of-range hidden-line markers.
                return nil
            }
        }
        guard !commandRows.isEmpty, commandRows[0].hasPrefix("   ") else { return nil }

        var logicalLines: [[String]] = []
        for row in commandRows {
            if row.hasPrefix("   ") {
                logicalLines.append([String(row.dropFirst(3))])
            } else {
                guard !logicalLines.isEmpty else { return nil }
                logicalLines[logicalLines.count - 1].append(row)
            }
        }
        let summary = logicalLines.map { $0.joined(separator: " ") }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }

        return AgyParsedDialog(
            visibleLogicalLines: logicalLines,
            hiddenLineCount: hiddenLineCount,
            sandboxBypass: sandboxBypass,
            fullDialog: rawRows.joined(separator: "\n"),
            displaySummary: String(summary.prefix(4000)),
            scope: scope
        )
    }

    private static func extractSharedScope(
        option2: String,
        option3: String,
        convPrefix: String,
        convSuffix: String,
        persistPrefix: String
    ) -> String? {
        guard option2.hasPrefix(convPrefix), option2.hasSuffix(convSuffix),
              option2.count > convPrefix.count + convSuffix.count else { return nil }
        let scope = String(option2.dropFirst(convPrefix.count).dropLast(convSuffix.count))
        guard !scope.isEmpty else { return nil }
        guard option3.hasPrefix(persistPrefix), option3.hasSuffix(")"),
              let marker = option3.range(of: "' (Persist to ", options: .backwards) else { return nil }
        let scopeStart = option3.index(option3.startIndex, offsetBy: persistPrefix.count)
        guard marker.lowerBound > scopeStart else { return nil }
        let scope3 = String(option3[scopeStart..<marker.lowerBound])
        guard !scope3.isEmpty,
              scope == scope3 || scope.filter({ !$0.isWhitespace }) == scope3.filter({ !$0.isWhitespace }) else { return nil }
        let targetEnd = option3.index(before: option3.endIndex)
        guard marker.upperBound < targetEnd else { return nil }
        let target = String(option3[marker.upperBound..<targetEnd])
        guard !target.isEmpty, !target.contains("'"), !target.contains(")"),
              !target.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return scope3.count <= scope.count ? scope3 : scope
    }

    private static func parseHiddenLineCount(_ trimmed: String) -> Int? {
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = hiddenLinesPattern.firstMatch(in: trimmed, range: range),
              match.numberOfRanges == 2,
              let countRange = Range(match.range(at: 1), in: trimmed),
              let count = Int(trimmed[countRange]),
              (1...maxHiddenLines).contains(count) else { return nil }
        return count
    }

    /// Tracks CommonMark fenced code blocks by fence character (` or ~), opening run length,
    /// and the CommonMark §4.5 indentation limit (0..3 leading ASCII spaces).
    package static func hasOpenPrecedingFence(_ rows: ArraySlice<String>) -> Bool {
        var openFence: (char: Character, length: Int)? = nil
        for row in rows {
            let leadingSpaces = row.prefix { $0 == " " }.count
            guard leadingSpaces <= 3 else { continue }
            let rest = row.dropFirst(leadingSpaces)
            guard let first = rest.first, first == "`" || first == "~" else { continue }
            var runLength = 0
            var idx = rest.startIndex
            while idx < rest.endIndex, rest[idx] == first {
                runLength += 1
                idx = rest.index(after: idx)
            }
            guard runLength >= 3 else { continue }
            let remainder = rest[idx...]
            if let open = openFence {
                if first == open.char, runLength >= open.length,
                   remainder.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    openFence = nil
                }
            } else {
                // CommonMark forbids backticks inside a backtick info string.
                if first == "`", remainder.contains("`") { continue }
                openFence = (first, runLength)
            }
        }
        return openFence != nil
    }

    private static func trimTrailingSpaces(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let before = text.index(before: end)
            if text[before] == " " || text[before] == "\t" { end = before }
            else { break }
        }
        return String(text[..<end])
    }
}
