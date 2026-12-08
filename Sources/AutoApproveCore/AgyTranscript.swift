import Foundation
import Darwin

package enum AgyTranscript {
    struct Turn {
        let prompt: String
        let step: Int
        let answer: String
        let date: Date
    }

    package struct PendingApproval: Equatable, Sendable {
        package let step: Int
        package let callIndex: Int
        package let toolName: String
        package let command: String
    }

    private struct CompactAnchor: Equatable {
        let step: Int
        let createdAt: String
        let callCount: Int
    }

    private enum LookupResult {
        case matched(PendingApproval)
        case needsFullTranscript(CompactAnchor)
        case none
    }

    /// Documented `run_command` arguments that cannot alter the command's working directory
    /// relative to the session's `cwd`. Unknown keys fail closed.
    private static let allowedCommandArgKeys: Set<String> = [
        "CommandLine", "BypassSandbox", "IsDaemon", "NotificationTimeoutSeconds", "WaitMsBeforeAsync", "toolSummary"
    ]

    /// Corroborates a visible `agy` 4-choice `Command` dialog against the owning conversation's
    /// latest live `PLANNER_RESPONSE` tool call in `transcript.jsonl` (binding strictly to the
    /// same step/timestamp/call-count in `transcript_full.jsonl` when `truncated_fields` is present).
    static func pendingApproval(conversation: String, dialog: AgyParsedDialog) -> PendingApproval? {
        guard let uuid = UUID(uuidString: conversation) else { return nil }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain")
        let directory = root.appendingPathComponent(uuid.uuidString.lowercased() + "/.system_generated/logs")
        guard directory.resolvingSymlinksInPath().path == directory.path else { return nil }
        let compact = directory.appendingPathComponent("transcript.jsonl")
        switch readLastRow(from: compact, limit: 262_144) {
        case .none: return nil
        case .row(let row):
            switch matchPendingRow(row: row, dialog: dialog, expectedAnchor: nil) {
            case .matched(let approval): return approval
            case .none: return nil
            case .needsFullTranscript(let anchor):
                let full = directory.appendingPathComponent("transcript_full.jsonl")
                guard case .row(let fullRow) = readLastRow(from: full, limit: 1_048_576) else { return nil }
                if case .matched(let approval) = matchPendingRow(row: fullRow, dialog: dialog, expectedAnchor: anchor) {
                    return approval
                }
                return nil
            }
        }
    }

    /// Returns the highest `step_index` proven completed in `conversation`'s transcript,
    /// or `nil` if the transcript cannot be safely inspected.
    package static func completedStepBound(conversation: String) -> Int? {
        guard let uuid = UUID(uuidString: conversation) else { return nil }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain")
        let directory = root.appendingPathComponent(uuid.uuidString.lowercased() + "/.system_generated/logs")
        guard directory.resolvingSymlinksInPath().path == directory.path else { return nil }
        let compact = directory.appendingPathComponent("transcript.jsonl")
        guard case .row(let row) = readLastRow(from: compact, limit: 262_144) else { return nil }
        if let bound = completedStepBound(row: row) { return bound }
        let full = directory.appendingPathComponent("transcript_full.jsonl")
        guard case .row(let fullRow) = readLastRow(from: full, limit: 1_048_576) else { return nil }
        return completedStepBound(row: row, fullRow: fullRow)
    }

    /// Returns `true` only when `conversation` has no pending turn on disk: either its transcript
    /// file has not been created yet (or is empty) for a brand-new conversation, OR its final row
    /// proves a completed `PLANNER_RESPONSE` text reply with zero pending tool calls.
    package static func isSessionStartClean(conversation: String) -> Bool {
        guard let uuid = UUID(uuidString: conversation) else { return false }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain")
        guard root.resolvingSymlinksInPath().path == root.path else { return false }
        let convDir = root.appendingPathComponent(uuid.uuidString.lowercased())
        let sysDir = convDir.appendingPathComponent(".system_generated")
        let logsDir = sysDir.appendingPathComponent("logs")
        for ancestor in [convDir, sysDir, logsDir] {
            var st = stat()
            if lstat(ancestor.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
            } else if errno != ENOENT {
                return false
            }
        }
        let compact = logsDir.appendingPathComponent("transcript.jsonl")
        var info = stat()
        if lstat(compact.path, &info) != 0 {
            return errno == ENOENT
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { return false }
        if info.st_size == 0 { return true }
        return isTurnIdle(conversation: conversation)
    }

    private static func modificationTime(_ info: stat) -> TimeInterval {
        TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
    }

    /// Returns `true` only when the local `brain` root exists as a real directory and the inactive
    /// `conversation` either has no directory on disk (`ENOENT`), has no readable/complete transcript,
    /// or has been untouched for at least `staleAfter` seconds without a provable completion step.
    /// Callers only invoke this under 200-cap pressure for inactive conversations to graduate old
    /// receipts into the completed FIFO (preserving replay protection while preventing cross-conversation starvation).
    package static func isConversationStaleInactive(
        conversation: String,
        brainRoot: URL? = nil,
        staleAfter: TimeInterval = 60,
        now: Date = Date()
    ) -> Bool {
        guard let uuid = UUID(uuidString: conversation) else { return false }
        let root = brainRoot ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain")
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0,
              (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              root.resolvingSymlinksInPath().path == root.path else { return false }
        let convDir = root.appendingPathComponent(uuid.uuidString.lowercased())
        var convInfo = stat()
        if lstat(convDir.path, &convInfo) != 0 {
            return errno == ENOENT
        }
        guard (convInfo.st_mode & S_IFMT) == S_IFDIR,
              convDir.resolvingSymlinksInPath().path == convDir.path else { return false }
        let sysDir = convDir.appendingPathComponent(".system_generated")
        let logsDir = sysDir.appendingPathComponent("logs")
        let compact = logsDir.appendingPathComponent("transcript.jsonl")
        let nowEpoch = now.timeIntervalSince1970
        var compactInfo = stat()
        if lstat(compact.path, &compactInfo) != 0 {
            guard errno == ENOENT else { return false }
            // Check the innermost existing ancestor directory (`logs` -> `.system_generated` -> `<uuid>`)
            // because unlinking/replacing `transcript.jsonl` updates `logsDir`'s mtime, not `convDir`'s.
            var parentMtime = modificationTime(convInfo)
            for candidate in [sysDir, logsDir] {
                var st = stat()
                if lstat(candidate.path, &st) == 0 {
                    guard (st.st_mode & S_IFMT) == S_IFDIR,
                          candidate.resolvingSymlinksInPath().path == candidate.path else { return false }
                    parentMtime = modificationTime(st)
                } else if errno != ENOENT {
                    return false
                } else {
                    break
                }
            }
            return nowEpoch - parentMtime >= staleAfter
        }
        guard (compactInfo.st_mode & S_IFMT) == S_IFREG,
              compactInfo.st_uid == getuid(),
              logsDir.resolvingSymlinksInPath().path == logsDir.path else { return false }
        let modified = modificationTime(compactInfo)
        guard nowEpoch - modified >= staleAfter else { return false }
        if compactInfo.st_size == 0 { return true }
        guard case .row(let row) = readLastRow(from: compact, limit: 262_144) else { return true }
        return completedStepBound(row: row) == nil
    }

    /// Returns `true` only when `conversation`'s final transcript row proves the last turn finished
    /// with a completed `PLANNER_RESPONSE` text reply and zero pending tool calls.
    package static func isTurnIdle(conversation: String) -> Bool {
        guard let uuid = UUID(uuidString: conversation) else { return false }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain")
        let directory = root.appendingPathComponent(uuid.uuidString.lowercased() + "/.system_generated/logs")
        guard directory.resolvingSymlinksInPath().path == directory.path else { return false }
        let compact = directory.appendingPathComponent("transcript.jsonl")
        guard case .row(let row) = readLastRow(from: compact, limit: 262_144) else { return false }
        if isTurnIdle(row: row) { return true }
        let full = directory.appendingPathComponent("transcript_full.jsonl")
        guard case .row(let fullRow) = readLastRow(from: full, limit: 1_048_576) else { return false }
        return isTurnIdle(row: row, fullRow: fullRow)
    }

    package static func isTurnIdle(row: Data, fullRow: Data? = nil) -> Bool {
        guard let step = strictStepIndex(in: row),
              let record = (try? JSONSerialization.jsonObject(with: row)) as? JSONObject,
              record["source"] as? String == "MODEL",
              record["type"] as? String == "PLANNER_RESPONSE",
              record["status"] as? String == "DONE" else { return false }
        if let calls = record["tool_calls"] {
            guard let array = calls as? [JSONObject], array.isEmpty else { return false }
        }
        if record["truncated_fields"] == nil {
            guard let content = record["content"] as? String, !content.isEmpty else { return false }
            return true
        }
        // Only fall back to `transcript_full.jsonl` when bound to the exact same `(step_index, created_at)` anchor.
        guard let fullRow,
              let createdAt = record["created_at"] as? String, !createdAt.isEmpty,
              strictStepIndex(in: fullRow) == step,
              let fullRecord = (try? JSONSerialization.jsonObject(with: fullRow)) as? JSONObject,
              fullRecord["created_at"] as? String == createdAt else { return false }
        return isTurnIdle(row: fullRow, fullRow: nil)
    }

    /// Scans the raw UTF-8 bytes of a top-level JSON object for `"step_index"` and parses its exact
    /// RFC 8259 non-negative base-10 integer token without Foundation float/bool coercion.
    /// Rejects fractional values (`1.0`, `1.0000000000000000001`), exponents (`1e0`), leading zeros (`01`),
    /// negative numbers, strings, booleans, duplicate `"step_index"` keys, and malformed JSON.
    private static func strictStepIndex(in row: Data) -> Int? {
        let bytes = Array(row)
        let count = bytes.count
        var i = 0

        func skipWS() {
            while i < count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }

        func isHex(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }

        func scanString() -> (start: Int, end: Int, hasEscape: Bool)? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            i += 1
            let contentStart = i
            var hasEscape = false
            while i < count {
                let b = bytes[i]
                if b == 0x5C {
                    hasEscape = true
                    i += 1
                    guard i < count else { return nil }
                    switch bytes[i] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        i += 1
                    case 0x75:
                        guard i + 4 < count,
                              isHex(bytes[i + 1]), isHex(bytes[i + 2]),
                              isHex(bytes[i + 3]), isHex(bytes[i + 4]) else { return nil }
                        i += 5
                    default:
                        return nil
                    }
                } else if b == 0x22 {
                    let contentEnd = i
                    i += 1
                    return (contentStart, contentEnd, hasEscape)
                } else if b < 0x20 {
                    return nil
                } else {
                    i += 1
                }
            }
            return nil
        }

        func decodeKey(_ span: (start: Int, end: Int, hasEscape: Bool)) -> String? {
            if !span.hasEscape {
                return String(bytes: bytes[span.start..<span.end], encoding: .utf8)
            }
            return try? JSONDecoder().decode(String.self, from: Data(bytes[(span.start - 1)...span.end]))
        }

        func skipValue(depth: Int) -> Bool {
            guard depth <= 128 else { return false }
            skipWS()
            guard i < count else { return false }
            switch bytes[i] {
            case 0x22:
                return scanString() != nil
            case 0x7B:
                i += 1
                skipWS()
                if i < count, bytes[i] == 0x7D { i += 1; return true }
                while true {
                    skipWS()
                    guard scanString() != nil else { return false }
                    skipWS()
                    guard i < count, bytes[i] == 0x3A else { return false }
                    i += 1
                    guard skipValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard i < count else { return false }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x7D { i += 1; return true }
                    return false
                }
            case 0x5B:
                i += 1
                skipWS()
                if i < count, bytes[i] == 0x5D { i += 1; return true }
                while true {
                    guard skipValue(depth: depth + 1) else { return false }
                    skipWS()
                    guard i < count else { return false }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x5D { i += 1; return true }
                    return false
                }
            default:
                let start = i
                while i < count {
                    let b = bytes[i]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2C || b == 0x5D || b == 0x7D {
                        break
                    }
                    i += 1
                }
                return i > start
            }
        }

        skipWS()
        guard i < count, bytes[i] == 0x7B else { return nil }
        i += 1
        skipWS()
        if i < count, bytes[i] == 0x7D { return nil }
        var foundStep: Int? = nil
        while true {
            skipWS()
            guard let keySpan = scanString(), let key = decodeKey(keySpan) else { return nil }
            skipWS()
            guard i < count, bytes[i] == 0x3A else { return nil }
            i += 1
            skipWS()
            if key == "step_index" {
                guard !keySpan.hasEscape, foundStep == nil else { return nil }
                let valStart = i
                while i < count {
                    let b = bytes[i]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2C || b == 0x7D {
                        break
                    }
                    i += 1
                }
                let token = bytes[valStart..<i]
                guard !token.isEmpty,
                      token.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      token.count == 1 || token.first != 0x30,
                      let text = String(bytes: token, encoding: .ascii),
                      let parsed = Int(text), parsed >= 0 else { return nil }
                foundStep = parsed
            } else {
                guard skipValue(depth: 1) else { return nil }
            }
            skipWS()
            guard i < count else { return nil }
            if bytes[i] == 0x2C { i += 1; continue }
            if bytes[i] == 0x7D { i += 1; break }
            return nil
        }
        skipWS()
        guard i == count else { return nil }
        return foundStep
    }

    package static func completedStepBound(row: Data, fullRow: Data? = nil) -> Int? {
        guard let step = strictStepIndex(in: row),
              let record = (try? JSONSerialization.jsonObject(with: row)) as? JSONObject,
              let source = record["source"] as? String,
              let type = record["type"] as? String,
              let status = record["status"] as? String,
              status == "DONE" else { return nil }
        // Positive allowlist of verified completed transcript row shapes only.
        if source == "MODEL", type == "PLANNER_RESPONSE" {
            if let calls = record["tool_calls"] {
                guard let array = calls as? [JSONObject] else { return nil }
                if !array.isEmpty {
                    return step > 0 ? step - 1 : nil
                }
            }
            if record["truncated_fields"] == nil, let content = record["content"] as? String, !content.isEmpty {
                return step
            }
            if let fullRow, isTurnIdle(row: row, fullRow: fullRow) {
                return step
            }
            return nil
        }
        if type == "GENERIC", ["MODEL", "TOOL", "SYSTEM"].contains(source) {
            return step
        }
        if source == "USER_EXPLICIT", type == "USER_INPUT" {
            return step
        }
        return nil
    }

    private enum LastRowRead {
        case row(Data)
        case none
    }

    private static func readLastRow(from url: URL, limit: Int) -> LastRowRead {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .none }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { return .none }
        let start = max(0, info.st_size - Int64(limit))
        guard (try? file.seek(toOffset: UInt64(start))) != nil,
              let bytes = try? file.read(upToCount: limit), bytes.last == 10 else { return .none }
        let body = bytes.dropLast()
        let previous = body.lastIndex(of: 10)
        // If the final row itself exceeded `limit`, fail closed rather than guessing from a truncated tail.
        guard start == 0 || previous != nil else { return .none }
        let slice = body.suffix(from: previous.map { $0 + 1 } ?? body.startIndex)
        guard !slice.isEmpty else { return .none }
        return .row(Data(slice))
    }

    /// Evaluates transcript JSONL rows (oldest to newest) for a pending `run_command` call matching `dialog`.
    /// Requires the final row itself to be the active `PLANNER_RESPONSE` with zero subsequent result rows
    /// so partially completed parallel steps without per-call result IDs fail closed.
    package static func pendingApproval(rows: [Data], fullRows: [Data]? = nil, dialog: AgyParsedDialog) -> PendingApproval? {
        guard let last = rows.last else { return nil }
        switch matchPendingRow(row: last, dialog: dialog, expectedAnchor: nil) {
        case .matched(let approval): return approval
        case .none: return nil
        case .needsFullTranscript(let anchor):
            guard let fullLast = fullRows?.last else { return nil }
            if case .matched(let approval) = matchPendingRow(row: fullLast, dialog: dialog, expectedAnchor: anchor) {
                return approval
            }
            return nil
        }
    }

    /// Convenience single-row helper for tests checking a pending `run_command` row.
    package static func pendingCommandStep(row: Data, command: String, sandboxBypass: Bool = false) -> Int? {
        let lines = command.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { [$0] }
        let dialog = AgyParsedDialog(
            visibleLogicalLines: lines,
            hiddenLineCount: 0,
            sandboxBypass: sandboxBypass,
            fullDialog: "",
            displaySummary: command,
            scope: ""
        )
        return pendingApproval(rows: [row], dialog: dialog)?.step
    }

    private static func matchPendingRow(row: Data, dialog: AgyParsedDialog, expectedAnchor: CompactAnchor?) -> LookupResult {
        guard let step = strictStepIndex(in: row),
              let record = (try? JSONSerialization.jsonObject(with: row)) as? JSONObject,
              record["source"] as? String == "MODEL",
              record["type"] as? String == "PLANNER_RESPONSE",
              record["status"] as? String == "DONE",
              let calls = record["tool_calls"] as? [JSONObject], !calls.isEmpty else { return .none }
        let createdAt = record["created_at"] as? String
        if let expectedAnchor {
            guard record["truncated_fields"] == nil,
                  step == expectedAnchor.step,
                  createdAt == expectedAnchor.createdAt,
                  calls.count == expectedAnchor.callCount else { return .none }
        } else if record["truncated_fields"] != nil {
            guard let createdAt, !createdAt.isEmpty else { return .none }
            return .needsFullTranscript(CompactAnchor(step: step, createdAt: createdAt, callCount: calls.count))
        }

        var matches: [PendingApproval] = []
        for (index, call) in calls.enumerated() {
            guard let name = call["name"] as? String, !name.isEmpty else { return .none }
            guard name == "run_command" else { continue }
            // Never skip an unrecognized or malformed sibling `run_command` call in the same step:
            // if it could own the visible Command panel (e.g. with an alternate working directory), fail closed.
            guard let args = call["args"] as? [String: String],
                  Set(args.keys).isSubset(of: allowedCommandArgKeys),
                  let literal = args["CommandLine"],
                  let command = decodeJSONString(literal),
                  !command.isEmpty else { return .none }
            let callBypass: Bool
            if let bypass = args["BypassSandbox"] {
                guard bypass == "true" || bypass == "false" else { return .none }
                callBypass = bypass == "true"
            } else {
                callBypass = false
            }
            if let isDaemon = args["IsDaemon"] {
                guard isDaemon == "true" || isDaemon == "false" else { return .none }
            }
            if let summary = args["toolSummary"] {
                guard decodeJSONString(summary) != nil else { return .none }
            }
            if let waitMs = args["WaitMsBeforeAsync"] {
                guard decodeJSONNonNegativeInt(waitMs) != nil else { return .none }
            }
            if let notifySec = args["NotificationTimeoutSeconds"] {
                guard decodeJSONNonNegativeInt(notifySec) != nil else { return .none }
            }
            guard commandMatchesDialog(command, visibleLogicalLines: dialog.visibleLogicalLines, hiddenLineCount: dialog.hiddenLineCount) else { continue }
            guard callBypass == dialog.sandboxBypass else { return .none }
            matches.append(PendingApproval(step: step, callIndex: index, toolName: "run_command", command: command))
        }
        // Require a single unambiguous matching `run_command` in the active planner step.
        guard matches.count == 1 else { return .none }
        return .matched(matches[0])
    }

    private static func decodeJSONString(_ literal: String) -> String? {
        try? JSONDecoder().decode(String.self, from: Data(literal.utf8))
    }

    private static func decodeJSONNonNegativeInt(_ literal: String) -> Int? {
        guard !literal.isEmpty, literal.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              literal.count == 1 || !literal.hasPrefix("0"),
              let value = Int(literal), value >= 0 else { return nil }
        return value
    }

    /// Preserves logical newline boundaries strictly; never flattens newlines into spaces.
    /// Uses subtraction for hidden line verification to prevent integer overflow.
    package static func commandMatchesDialog(_ command: String, visibleLogicalLines: [[String]], hiddenLineCount: Int) -> Bool {
        guard !visibleLogicalLines.isEmpty, hiddenLineCount >= 0 else { return false }
        let normalized = command.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let actualLines = normalized.components(separatedBy: "\n")
        guard hiddenLineCount <= actualLines.count,
              actualLines.count - hiddenLineCount == visibleLogicalLines.count else { return false }
        for index in 0..<visibleLogicalLines.count {
            guard logicalLineMatches(segments: visibleLogicalLines[index], expected: actualLines[index]) else { return false }
        }
        return true
    }

    private static func logicalLineMatches(segments: [String], expected: String) -> Bool {
        guard !segments.isEmpty else { return false }
        if segments.count == 1 {
            return segments[0] == expected || segments[0] == trimTrailingSpaces(expected)
        }
        let target = trimTrailingSpaces(expected)
        var cursor = target.startIndex
        for (idx, segment) in segments.enumerated() {
            let piece = trimTrailingSpaces(segment)
            if idx > 0 {
                // Terminal wrapping within a single logical line absorbs only horizontal whitespace at the wrap edge.
                while cursor < target.endIndex {
                    let ch = target[cursor]
                    if ch == " " || ch == "\t" {
                        cursor = target.index(after: cursor)
                    } else {
                        break
                    }
                }
            }
            guard !piece.isEmpty else { return false }
            guard target[cursor...].hasPrefix(piece) else { return false }
            cursor = target.index(cursor, offsetBy: piece.count)
        }
        while cursor < target.endIndex {
            let ch = target[cursor]
            guard ch == " " || ch == "\t" else { return false }
            cursor = target.index(after: cursor)
        }
        return true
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

    static func finalTurn(path: String? = nil, conversation: String, messageID: UUID? = nil) -> Turn? {
        guard UUID(uuidString: conversation) != nil else { return nil }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain")
        let directory = root.appendingPathComponent(conversation).appendingPathComponent(".system_generated/logs").standardizedFileURL
        let file = directory.appendingPathComponent("transcript.jsonl")
        guard path.map({ file.path == URL(fileURLWithPath: $0).standardizedFileURL.path }) ?? true,
              directory.resolvingSymlinksInPath().path == directory.path else { return nil }

        func read(_ url: URL) -> Turn? {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { return nil }
            let start = max(0, info.st_size - 1_048_576)
            guard (try? handle.seek(toOffset: UInt64(start))) != nil,
                  let bytes = try? handle.read(upToCount: 1_048_576) else { return nil }
            var lines = bytes.split(separator: 10)[...]
            if start > 0 { lines = lines.dropFirst() }
            var prompt: String?, turn: Turn?, matched: Turn?
            for line in lines {
                guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? JSONObject else { return nil }
                if row["source"] as? String == "USER_EXPLICIT", row["type"] as? String == "USER_INPUT" {
                    if let messageID, let turn, SessionGroupMessage.terminalMessageID(turn.prompt) == messageID { matched = turn }
                    prompt = nil
                    turn = nil
                    guard row["truncated_fields"] == nil, let content = row["content"] as? String,
                          content.hasPrefix("<USER_REQUEST>"), let end = content.range(of: "</USER_REQUEST>") else { continue }
                    prompt = String(content[..<end.lowerBound].dropFirst("<USER_REQUEST>".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if row["source"] as? String == "MODEL", row["type"] as? String == "PLANNER_RESPONSE" {
                    turn = nil
                    guard let prompt, row["status"] as? String == "DONE", row["truncated_fields"] == nil,
                          let step = row["step_index"] as? Int, let answer = row["content"] as? String, !answer.isEmpty,
                          let timestamp = row["created_at"] as? String else { continue }
                    guard let date = InternetTimestamp.shared.date(from: timestamp) else { continue }
                    turn = Turn(prompt: prompt, step: step, answer: answer, date: date)
                }
            }
            if let messageID { return turn.flatMap { SessionGroupMessage.terminalMessageID($0.prompt) == messageID ? $0 : nil } ?? matched }
            return turn
        }
        return read(file) ?? read(directory.appendingPathComponent("transcript_full.jsonl"))
    }
}
