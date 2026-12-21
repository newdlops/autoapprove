import Foundation

private enum PromptPattern {
    static let selectedFirst = try! NSRegularExpression(pattern: #"^[›❯»>]\s*1\.\s+"#)
    static let selectionMarker = try! NSRegularExpression(pattern: #"^[›❯»>]"#)
    static let numericQuestion = try! NSRegularExpression(pattern: #"^[0-9]+\?$"#)
    static let shellCommand = try! NSRegularExpression(pattern: #"^\$\s+\S"#)
    static let numberedLine = try! NSRegularExpression(pattern: #"^\d+\s"#)
    static let footerHint = try! NSRegularExpression(pattern: #"(?i)^(?:(?:press )?enter to (?:confirm|select|submit)|esc to cancel|tab to amend|ctrl-g to edit|tab/arrow keys to navigate|o to open thread)"#)
    static let footerPattern: String = {
        let action = #"(?:(?:press\s+)?enter\s+to\s+(?:confirm|select|submit)|esc\s+to\s+cancel|tab\s+to\s+amend|ctrl-g\s+to\s+edit|tab/arrow\s+keys\s+to\s+navigate|o\s+to\s+open\s+thread)"#
        return "(?i)^" + action + #"(?:(?:\s*(?:[,·•|/]|or|and)\s*|\s+)"# + action + #")*[.!]?$"#
    }()
    static let completeFooter = try! NSRegularExpression(pattern: footerPattern)
    static let compactFooter = try! NSRegularExpression(pattern: footerPattern.replacingOccurrences(of:#"\s+"#,with:"").replacingOccurrences(of:#"\s*"#,with:""))
}

import CryptoKit
import CoreFoundation

public struct ApprovalPrompt: Equatable, Sendable {
    public var summary: String
    public var answer: String
    public var fingerprint: String
    public var dialog: String
    public var identity: String { PromptDetector.fingerprint(dialog) }
    /// Request content before the choices, independent of terminal wrapping and shortcut labels.
    /// Used only to suppress duplicates; delivery still validates the complete original dialog.
    public var requestIdentity: String
    /// A known request boundary lets a consecutive dialog retire the preceding reservation.
    public var hasRequestBoundary: Bool = true
    var fileEditDestination: String? = nil
    var serverVerifiedFence: Bool = false
    var scrollingCodexCommand: CodexScreenCommand.ScrollingMenu? = nil
    var verifiedServerCommand: String? = nil
    var verifiedServerCommandCWD: String? = nil
    var verifiedServerItemKey: String? = nil
    var agyToolName: String? = nil
}

public enum PromptDetector {
    private static let hexDigits = Array("0123456789abcdef".utf8)
    public static func fingerprint(_ screen: String) -> String {
        var hex: [UInt8] = []; hex.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(screen.utf8)) {
            hex.append(hexDigits[Int(byte >> 4)]); hex.append(hexDigits[Int(byte & 15)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
    /// Matches complete, active CLI permission dialogs. Arbitrary yes/no text is never sufficient.
    public static func detect(_ screen: String, agent: AgentKind) -> ApprovalPrompt? {
        detect(screen, agent: agent, prepared: DetectionLines(screen))
    }

    /// Parses a candidate with code fences or a scrolling command menu. Callers must
    /// corroborate the request with the owning Codex server before taking action.
    package static func detectServerVerifiedCodex(_ screen: String) -> ApprovalPrompt? {
        detectServerVerifiedCodex(screen, prepared: DetectionLines(screen))
    }

    static func detectServerVerifiedCodex(_ screen: String, prepared: DetectionLines) -> ApprovalPrompt? {
        detect(screen, agent: .codex, prepared: prepared, allowFencedCodex: true)
    }

    static func detect(_ screen: String, agent: AgentKind, prepared: DetectionLines, allowFencedCodex: Bool = false) -> ApprovalPrompt? {
        if agent == .agy {
            guard let parsed = AgyCommandDialog.parse(screen) else { return nil }
            return ApprovalPrompt(summary: parsed.displaySummary, answer: "", fingerprint: fingerprint(screen),
                dialog: parsed.fullDialog, requestIdentity: fingerprint(parsed.fullDialog))
        }
        guard agent != .shell else { return nil }
        // Ordinary frames inspect only a bounded tail. A complete current Codex
        // menu may need its heading above that tail when the request is long.
        let rawLines: [String], lines: [String]
        if agent == .codex, !allowFencedCodex, let native = prepared.nativeCodexDialog() {
            switch native {
            case .absent: return nil
            case .rows(let rows):
                rawLines = rows
                lines = rows.map { $0.trimmingCharacters(in: .whitespaces) }
            }
        } else {
            guard permissionHeading(prepared, agent: agent) != nil else { return nil }
            rawLines = prepared.raw
            lines = prepared.trimmed
        }
        guard let heading = permissionHeading(lines, agent: agent) else { return nil }
        let promptIndex = heading.index
        // A long command can push its title beyond the old 32-line window.
        guard agent == .codex || lines.count - promptIndex <= 300 else { return nil }
        let dialog = Array(lines[promptIndex...]), indents = rawLines[promptIndex...].map { $0.prefix { $0 == " " }.count }
        guard let selectedYes = dialog.firstIndex(where: { PromptPattern.selectedFirst.matchesScreenText($0) }) else { return nil }
        let rows = optionRows(dialog, indents: indents, from: selectedYes)
        let lastOption = rows.last ?? selectedYes
        guard let footerStart = dialogFooterStart(in: dialog, after: lastOption) else { return nil }
        guard rows.filter({ PromptPattern.selectionMarker.matchesScreenText(dialog[$0]) }).count == 1 else { return nil }
        var labels: [String] = [], labelColumn = 0
        for index in selectedYes..<footerStart {
            let line = dialog[index]
            if rows.contains(index) {
                let prefix = "^[›❯»>]?\\s*" + String(labels.count + 1) + #"\.\s+"#
                guard let range = line.range(of: prefix, options: .regularExpression) else { return nil }
                labels.append(String(line[range.upperBound...]))
                labelColumn = indents[index] + line.distance(from: line.startIndex, to: range.upperBound)
            } else if !line.isEmpty {
                // Narrow terminal windows can wrap a permission scope onto another line. Wrapped
                // text keeps the label's column and may start with `>`; a selection cursor may not.
                guard indents[index] >= labelColumn || !PromptPattern.selectionMarker.matchesScreenText(line) else { return nil }
                labels[labels.count - 1] += " " + line
            }
        }
        let isToolPermission = agent == .codex && (heading.marker == "Allow " || heading.marker == "Approve app tool call?")
        if isToolPermission {
            guard YesNoConfirmation.isToolPermissionMenu(labels) else { return nil }
        }
        let permissionLabels=agent == .codex ? labels.map(YesNoConfirmation.codexTerminalLabel):labels
        var scrollingMenu: CodexScreenCommand.ScrollingMenu?
        if YesNoConfirmation.singleApprovalIndex(permissionLabels) != 0 {
            guard allowFencedCodex, agent == .codex,
                  heading.marker == "Would you like to run the following command?",
                  lines[..<promptIndex].filter({ $0.hasPrefix("```") }).count % 2 == 0,
                  let menu = CodexScreenCommand.ScrollingMenu(dialog: dialog, indents: indents,
                      choices: rows, footer: footerStart, selectedWidth: rawLines[promptIndex + selectedYes].count) else { return nil }
            scrollingMenu = menu
        }
        let summary = dialog.prefix(selectedYes).filter { !$0.isEmpty }.joined(separator: "\n")
        if allowFencedCodex && agent == .codex {
            // Even with server corroboration, reject menus whose choices or footer contain code fences.
            guard !summary.isEmpty,
                  !dialog[selectedYes...].contains(where: { $0.contains("```") }) else { return nil }
        } else {
            guard !dialog.contains(where: { $0.contains("```") }), !summary.isEmpty,
                  lines[..<promptIndex].filter({ $0.hasPrefix("```") }).count % 2 == 0 else { return nil }
        }
        // Claude prints the command/edit before its confirmation heading. Keep that context in validation.
        let start = agent == .claude ? 0 : promptIndex
        let context = rawLines[start..<(promptIndex + selectedYes)].joined(separator: "\n")
        // A Claude panel puts its command/file before the confirmation heading. Bound its
        // identity at a known panel title so scrollback changes cannot replay that request.
        // Unknown panel layouts keep the conservative reservation until work is observed.
        let requestStart = agent == .claude ? claudePanelStart(lines, before: promptIndex, marker: heading.marker) : promptIndex
        let identityContext = rawLines[(requestStart ?? start)..<(promptIndex + selectedYes)].joined(separator: "\n")
        let compactIdentity = identityContext.filter {
            // Keep Character whitespace semantics for CRLF and combined scalars.
            if let ascii = $0.asciiValue { return ascii != 32 && (ascii < 9 || ascii > 13) }
            return !$0.isWhitespace
        }
        return ApprovalPrompt(summary: String(context.suffix(4000)), answer: "1", fingerprint: fingerprint(screen),
            dialog: rawLines[start...].joined(separator: "\n"), requestIdentity: fingerprint(compactIdentity),
            hasRequestBoundary: requestStart != nil,
            fileEditDestination: agent == .claude ? claudeEditDestination(lines, start: requestStart, heading: promptIndex, selected: promptIndex + selectedYes) : nil,
            serverVerifiedFence: allowFencedCodex && agent == .codex, scrollingCodexCommand: scrollingMenu)
    }

    public static func normalizedLines(_ screen: String) -> [String] {
        let scalars = screen.unicodeScalars
        var lines: [String] = []
        lines.reserveCapacity(64)
        var start = scalars.startIndex
        var index = start
        var lineIsASCII = true
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar.value == 10 || scalar.value == 13 {
                let line = String(scalars[start..<index])
                lines.append(lineIsASCII ? line : line.precomposedStringWithCanonicalMapping)
                lineIsASCII = true
                if scalar.value == 13 {
                    let next = scalars.index(after: index)
                    if next < scalars.endIndex, scalars[next].value == 10 { index = next }
                }
                index = scalars.index(after: index)
                start = index
            } else {
                lineIsASCII = lineIsASCII && scalar.isASCII
                index = scalars.index(after: index)
            }
        }
        let line = String(scalars[start..<scalars.endIndex])
        lines.append(lineIsASCII ? line : line.precomposedStringWithCanonicalMapping)
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return lines
    }

    /// Bulk UTF-16 reads avoid per-scalar Objective-C calls for Cocoa frames.
    /// Scratch storage is bounded; byte counts precede NFC and trailing-row removal.
    static func normalizedLinesAndUTF8ByteCount(_ screen: String) -> (lines: [String], byteCount: Int) {
        let source = screen as NSString
        let length = source.length
        guard length > 0 else { return ([], 0) }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: min(4096, length)) { buffer in
            var lines: [String] = []; lines.reserveCapacity(64)
            var totalBytes = 0, rowBytes = 0, rowStart = 0, offset = 0
            var rowASCII = true, previousHigh = false, afterCR = false, invalid = false

            func appendRow(endingAt end: Int) {
                let range = NSRange(location: rowStart, length: end - rowStart)
                guard range.length > 0 else { lines.append(""); return }
                if !rowASCII, !invalid {
                    if rowStart >= offset, end <= offset + buffer.count,
                       let normalized = CFStringCreateMutable(kCFAllocatorDefault, 0) {
                        // Copy a complete row from the loaded chunk into owned
                        // storage before this scratch buffer is reused.
                        CFStringAppendCharacters(normalized, buffer.baseAddress!.advanced(by: rowStart - offset), range.length)
                        CFStringNormalize(normalized, .C)
                        lines.append(normalized as String)
                    } else {
                        // Rows crossing chunks retain their original Cocoa
                        // storage until the same per-row NFC operation.
                        lines.append(source.substring(with: range).precomposedStringWithCanonicalMapping)
                    }
                    return
                }
                var encoded = false
                var line = ""
                if !invalid {
                    line = String(unsafeUninitializedCapacity: rowBytes) { output in
                        var used = 0, remaining = NSRange(location: 0, length: 0)
                        let success = source.getBytes(output.baseAddress, maxLength: output.count,
                            usedLength: &used, encoding: String.Encoding.utf8.rawValue, options: [],
                            range: range, remaining: &remaining)
                        encoded = success && used == rowBytes && remaining.length == 0
                        return encoded ? used : 0
                    }
                }
                if !encoded {
                    // Preserve the previous replacement-scalar behavior without
                    // copying an entire malformed row into a second UTF-16 array.
                    let scalars = screen.unicodeScalars
                    let start = String.Index(utf16Offset: range.location, in: screen)
                    let end = String.Index(utf16Offset: range.location + range.length, in: screen)
                    line = String(scalars[start..<end])
                }
                lines.append(rowASCII ? line : line.precomposedStringWithCanonicalMapping)
            }

            while offset < length {
                let count = min(buffer.count, length - offset)
                source.getCharacters(buffer.baseAddress!, range: NSRange(location: offset, length: count))
                for index in 0..<count {
                    let unit = buffer[index], position = offset + index
                    let high = unit >= 0xd800 && unit <= 0xdbff
                    let low = unit >= 0xdc00 && unit <= 0xdfff
                    if (previousHigh && !low) || (low && !previousHigh) { invalid = true }
                    // A high surrogate starts as a 3-byte replacement. A paired
                    // low adds one byte, including pairs split across buffers.
                    let width = unit < 0x80 ? 1 : unit < 0x800 ? 2 : low && previousHigh ? 1 : 3
                    totalBytes += width
                    previousHigh = high
                    if unit == 10 || unit == 13 {
                        if unit == 10 && afterCR { rowStart = position + 1; afterCR = false; continue }
                        appendRow(endingAt: position)
                        rowStart = position + 1; rowBytes = 0; rowASCII = true; invalid = false
                        afterCR = unit == 13
                    } else {
                        rowBytes += width; rowASCII = rowASCII && unit < 0x80; afterCR = false
                    }
                }
                offset += count
            }
            if previousHigh { invalid = true }
            appendRow(endingAt: length)
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
            return (lines, totalBytes)
        }
    }
    static func permissionMarkers(_ agent: AgentKind) -> [String] {
        agent == .codex
            ? ["Would you like to run the following command?", "Would you like to make the following edits?", codexTerminalInputMarker, "Approve app tool call?", "Allow "]
            : ["Do you want to proceed?", "Do you want to make this edit", "Do you want to create", "Do you want to allow"]
    }
    private static let codexTerminalInputMarker = "Would you like to send input to terminal "
    private static let codexHeadings = permissionMarkers(.codex).map { (marker: $0, compact: $0.filter { !$0.isWhitespace }) }
    private static let claudeHeadings = permissionMarkers(.claude).map { (marker: $0, compact: $0.filter { !$0.isWhitespace }) }
    /// Join only a complete, contiguous heading prefix. This accepts word/character wrapping
    /// without completing an ellipsis, crossing blank rows or consuming menu choices.
    static func permissionHeading(_ lines: [String], agent: AgentKind) -> (index: Int, end: Int, marker: String)? {
        permissionHeading(count: lines.count, lineAt: { lines[$0] }, agent: agent)
    }

    static func permissionHeading(_ prepared: DetectionLines, agent: AgentKind) -> (index: Int, end: Int, marker: String)? {
        let suffix = prepared.normalizedSuffix(300)
        if let heading = permissionHeading(count: suffix.rows.count, lineAt: { suffix.rows[$0] }, agent: agent) { return heading }
        guard agent == .codex, hasCompleteSelectedPermissionTail(suffix.rows) else { return nil }
        return permissionHeading(prepared.trimmed, agent: agent)
    }

    /// Extending a heading search requires a selected first choice and the
    /// complete final keyboard hint. Later output and clipped menus cannot opt in.
    private static func hasCompleteSelectedPermissionTail(_ raw: [String]) -> Bool {
        let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains(where: { PromptPattern.selectedFirst.matchesScreenText($0) }),
              let last = lines.lastIndex(where: isOption) else { return false }
        return dialogFooterStart(in: lines, after: last) != nil
    }

    /// Explain why a visible permission menu failed validation without making it actionable.
    static func codexPermissionHold(_ prepared: DetectionLines) -> (reason: String, fingerprint: String) {
        let lines = prepared.trimmed
        guard let heading = permissionHeading(lines, agent: .codex) else {
            return ("화면에서 승인 제목과 요청 본문을 확인할 수 없어 자동 승인을 보류했습니다.", fingerprint(lines.suffix(32).joined(separator: "\n")))
        }
        let identity = fingerprint(lines[heading.index...].joined(separator: "\n"))
        if lines[..<heading.index].filter({ $0.hasPrefix("```") }).count % 2 == 1 {
            return ("승인 제목 앞의 코드 블록이 닫혔는지 확인할 수 없어 자동 승인을 보류했습니다.", identity)
        }
        if lines[heading.index...].contains(where: { $0.contains("```") }) {
            return ("요청에 코드 블록 표시가 있어 실제 승인 메뉴와 예시를 구분할 수 없습니다. 원래 터미널에서 확인해주세요.", identity)
        }
        return ("승인 제목, 선택 항목과 확인 안내가 하나의 승인 요청인지 검증할 수 없습니다.", identity)
    }

    enum NativeCodexDialog {
        case absent
        case rows([String])
    }

    /// A known ASCII initial is only a negative filter. Controls, Unicode
    /// spacing and possible canonical compositions use the original operation.
    static func nativeASCIIRowInitial(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> UInt8? {
        var index = start
        while index < end, bytes[index] == 32 || bytes[index] == 9 { index += 1 }
        guard index < end else { return 0 }
        let first = bytes[index]
        return first >= 33 && first < 127 ? first : nil
    }

    static func nativeNormalizedRow(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> String {
        let row = bytes[range]
        let value = String(decoding: row, as: UTF8.self)
        return row.allSatisfy { $0 < 0x80 } ? value : value.precomposedStringWithCanonicalMapping
    }

    /// Unlike the untrimmed fence check for questions, permission dialogs count
    /// normalized, whitespace-trimmed fences in all preceding transcript rows.
    static func nativeCodexPrefixHasOpenFence(_ bytes: UnsafeBufferPointer<UInt8>, before end: Int) -> Bool {
        var index = 0, start = 0, open = false
        let limit = min(end, bytes.count)
        func isFence(_ end: Int) -> Bool {
            if let initial = nativeASCIIRowInitial(bytes, start: start, end: end), initial != 96 { return false }
            return nativeNormalizedRow(bytes, range: start..<end)
                .trimmingCharacters(in: .whitespaces).hasPrefix("```")
        }
        while index < limit {
            let byte = bytes[index]
            guard byte == 10 || byte == 13 else { index += 1; continue }
            if isFence(index) { open.toggle() }
            if byte == 13, index + 1 < limit, bytes[index + 1] == 10 { index += 1 }
            index += 1
            start = index
        }
        if start < limit, isFence(limit) { open.toggle() }
        return open
    }

    static func nativeCodexDialog(_ bytes: UnsafeBufferPointer<UInt8>) -> NativeCodexDialog {
        var spans = DetectionLines.nativeSuffixRanges(bytes)
        var normalized = [String?](repeating: nil, count: spans.count)
        func row(_ index: Int) -> String {
            if let value = normalized[index] { return value }
            let value = nativeNormalizedRow(bytes, range: spans[index])
            normalized[index] = value
            return value
        }
        func findHeading() -> (index: Int, end: Int, marker: String)? {
            permissionHeading(count: spans.count, lineAt: row, agent: .codex, mayStart: { index in
            guard let initial = nativeASCIIRowInitial(bytes, start: spans[index].lowerBound, end: spans[index].upperBound) else { return true }
            return initial == 65 || initial == 87 // Allow / Approve / Would
            })
        }
        var heading = findHeading()
        if heading == nil, spans.first?.lowerBound != 0,
           hasCompleteSelectedPermissionTail(spans.indices.map(row)) {
            spans = DetectionLines.nativeSuffixRanges(bytes, count: Int.max)
            normalized = [String?](repeating: nil, count: spans.count)
            heading = findHeading()
        }
        guard let heading, !nativeCodexPrefixHasOpenFence(bytes, before: spans[heading.index].lowerBound) else { return .absent }
        return .rows((heading.index..<spans.count).map(row))
    }

    static func permissionHeading(count: Int, lineAt: (Int) -> String,
                                          agent: AgentKind, mayStart: ((Int) -> Bool)? = nil,
                                          excludingAllow:Bool=false) -> (index: Int, end: Int, marker: String)? {
        let headings = agent == .codex ? codexHeadings : claudeHeadings
        for index in (0..<count).reversed() {
            if let mayStart, !mayStart(index) { continue }
            let first = lineAt(index).trimmingCharacters(in: .whitespaces)
            // Ordinary output and menu rows cannot start one of the ASCII headings.
            // Reject them before regex checks or rebuilding every marker for every row.
            guard let initial = first.first, headings.contains(where: { $0.compact.first == initial }) else { continue }
            let compact = first.filter { !$0.isWhitespace }
            let candidates = headings.filter { $0.compact.hasPrefix(compact) || compact.hasPrefix($0.compact) }
            guard !candidates.isEmpty, !isOption(first), !first.contains("```") else { continue }
            for (marker, expected) in candidates {
                if excludingAllow && marker == "Allow " {continue}
                var candidate = compact
                for row in index..<min(count, index + 8) {
                    let line = lineAt(row).trimmingCharacters(in: .whitespaces)
                    if row != index {
                        guard !line.isEmpty, !isOption(line), !line.contains("```") else { break }
                        candidate += line.filter { !$0.isWhitespace }
                    }
                    if candidate.hasPrefix(expected) {
                        if marker == codexTerminalInputMarker {
                            // The terminal ID and closing question mark must be present. Either
                            // can wrap, but an incomplete title or unrelated question cannot match.
                            let terminal = String(candidate.dropFirst(expected.count))
                            if PromptPattern.numericQuestion.matchesScreenText(terminal) {
                                return (index, row, marker)
                            }
                            guard terminal.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { break }
                            continue
                        }
                        // `Allow ` is a word prefix, not `Allowing` or another question.
                        if marker == "Allow " {
                            guard first.hasPrefix("Allow") else { break }
                            if let boundary = first.dropFirst(5).first, !boundary.isWhitespace { break }
                            if agent == .codex,index>0,
                               let enclosing=permissionHeading(count:index,lineAt:lineAt,agent:agent,mayStart:mayStart,excludingAllow:true),
                               enclosing.marker=="Would you like to run the following command?" {
                                let reason=(enclosing.end..<index).contains { position in
                                    let text=lineAt(position).trimmingCharacters(in:.whitespaces).lowercased()
                                    return text.hasPrefix("reason:") || text.hasPrefix("justification:")
                                }
                                let priorRequest=(enclosing.end..<index).contains { position in
                                    let text=lineAt(position).trimmingCharacters(in:.whitespaces)
                                    return isOption(text) || PromptPattern.shellCommand.matchesScreenText(text)
                                }
                                if reason && !priorRequest {
                                    var commandBelow=false
                                    for position in (row+1)..<count {
                                        let text=lineAt(position).trimmingCharacters(in:.whitespaces)
                                        if isOption(text){break}
                                        if PromptPattern.shellCommand.matchesScreenText(text) {commandBelow=true;break}
                                    }
                                    // A sentence in the reason before the real
                                    // command cannot replace its permission title.
                                    if commandBelow {break}
                                }
                            }
                        }
                        return (index, row, marker)
                    }
                    if !expected.hasPrefix(candidate) { break }
                }
            }
        }
        return nil
    }

    private static func claudePanelStart(_ lines: [String], before heading: Int, marker: String) -> Int? {
        let titles = ["Do you want to proceed?": "Bash command", "Do you want to create": "Create file", "Do you want to make this edit": "Edit file"]
        guard let title = titles[marker], let start = lines[..<heading].lastIndex(of: title) else { return nil }
        if permissionHeading(count: heading - start, lineAt: { lines[start + $0] }, agent: .claude) != nil { return nil }
        guard lines[..<start].filter({ $0.hasPrefix("```") }).count % 2 == 0 else { return nil }
        return start
    }
    private static func claudeEditDestination(_ rows: [String], start: Int?, heading: Int, selected: Int) -> String? {
        guard let start, start + 1 < heading, ["Create file", "Edit file"].contains(rows[start]) else { return nil }
        // The native panel names the path above the preview and repeats its name in the question.
        let pathRows = rows[(start + 1)..<heading].prefix { row in
            !row.isEmpty && !row.hasPrefix("╌") && !row.hasPrefix("─") &&
                !PromptPattern.numberedLine.matchesScreenText(row)
        }
        let path = pathRows.joined()
        let question = rows[heading..<selected].joined()
        let prefix = rows[start] == "Edit file" ? "Do you want to make this edit to " : "Do you want to create "
        guard !path.isEmpty, !path.contains("…"), question.hasPrefix(prefix), question.hasSuffix("?") else { return nil }
        let name = question.dropFirst(prefix.count).dropLast()
        guard name == path || name == (path as NSString).lastPathComponent else { return nil }
        return path
    }

    static let optionPrefix = #"^[›❯»>]?\s*[1-9][0-9]?\.\s+"#
    private static let optionExpression = try! NSRegularExpression(pattern: optionPrefix)
    static func isOption(_ line: String) -> Bool {
        // An ASCII option number or selection cursor must be the first nonspace
        // character. Ordinary output cannot match, so avoid its regex work entirely.
        guard let first = line.first, first.isWhitespace || "›❯»>123456789".contains(first) else { return false }
        return optionExpression.matchesScreenText(line)
    }
    /// A new option starts left of the previous label. A long label wraps at that label's
    /// column, where its text can look like a selection cursor (`=>`, `> file`) or `2. …`.
    static func optionRows(_ lines: [String], indents: [Int], from start: Int) -> [Int] {
        var rows: [Int] = [], labelColumn = Int.max
        for index in start..<lines.count where indents[index] < labelColumn {
            guard let prefix = optionExpression.screenRange(in: lines[index]) else { continue }
            rows.append(index)
            labelColumn = indents[index] + lines[index].distance(from: lines[index].startIndex, to: prefix.upperBound)
        }
        return rows
    }
    static func isDialogFooter(_ line: String) -> Bool {
        PromptPattern.footerHint.matchesScreenText(line)
            || line.allSatisfy { "─━╌- ".contains($0) }
    }

    /// The final option and the keyboard hint can both wrap in a narrow terminal.
    /// Require the entire remaining hint so later output cannot revive a stale dialog.
    static func dialogFooterStart(in lines: [String], after lastOption: Int) -> Int? {
        guard lastOption + 1 < lines.count else { return nil }
        // Claude Code 2.1.28x adds `· Tab to amend` while Yes or No is selected. Codex adds
        // `or o to open thread` when a sub-agent's request is shown in the parent session.
        let prefixes=["pressentertoconfirm","pressentertoselect","pressentertosubmit",
                      "entertoconfirm","entertoselect","entertosubmit","esctocancel",
                      "ctrl-gtoedit","tab/arrowkeystonavigate"]
        for start in (lastOption+1)..<lines.count {
            let first=lines[start].filter {!$0.isWhitespace}.lowercased()
            guard !first.isEmpty,prefixes.contains(where:{$0.hasPrefix(first)||first.hasPrefix($0)}) else {continue}
            let hint=lines[start...].filter {!$0.isEmpty && !$0.allSatisfy {"─━╌- ".contains($0)}}.joined(separator:" ")
            if PromptPattern.completeFooter.matchesScreenText(hint) {return start}
            // Terminal cells can hard-wrap inside `Press`, `enter` or `confirm`.
            // Only the fixed, complete hint grammar is whitespace-insensitive;
            // the original dialog and all later text still take part in validation.
            let compact=hint.filter {!$0.isWhitespace}
            if PromptPattern.compactFooter.matchesScreenText(compact) {return start}
            // Later hints cannot hide unrelated output after the first hint.
            return nil
        }
        return nil
    }
}
