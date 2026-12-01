import Foundation

package enum CodexProfileResume {
    package typealias Request = (String, JSONObject) throws -> JSONObject
    package enum Status { case ready, missing }

    static func showsMissingID(_ contents: String, id: String) -> Bool {
        guard UUID(uuidString: id) != nil else { return false }
        let recent = contents.split(whereSeparator: \.isNewline).suffix(8).joined()
        return recent.filter { !$0.isWhitespace }.lowercased().contains("error:nosavedsessionfoundwithid" + id.lowercased() + ".")
    }

    static func missing(_ entry: TerminalProfileEntry) -> TerminalProfileLaunchFailure {
        var failure = TerminalProfileLaunchFailure(.notSent, .unchanged, "이 로그인 홈에 대화 \(entry.conversationID)의 복원 기록이 없습니다.")
        failure.missingConversationID = entry.conversationID
        return failure
    }

    package static func check(_ entry: TerminalProfileEntry, verifyResume: Bool = false, request: Request) throws -> Status {
        let id = entry.conversationID
        var row: JSONObject?
        do {
            row = try request("thread/read", ["threadId": id, "includeTurns": false])["thread"] as? JSONObject
            guard row?["id"] as? String == id else { throw AppError.message("Codex가 다른 대화 ID를 반환했습니다.") }
        } catch let error as CodexControlRPCError where error.code == -32600 && error.reason == "thread not loaded: " + id {
            row = nil
        }
        // Most saved sessions already have a rollout. Inspecting its existence
        // avoids loading the thread or fetching any message history.
        if !verifyResume, let path = row?["path"] as? String, FileManager.default.isReadableFile(atPath: path) {
            return .ready
        }
        func resume() throws {
            let result = try request("thread/resume", ["threadId": id, "excludeTurns": true])
            guard (result["thread"] as? JSONObject)?["id"] as? String == id else {
                throw AppError.message("Codex가 원래 대화 ID를 복구하지 못했습니다.")
            }
        }
        do {
            try resume()
        } catch let error as CodexControlRPCError where error.code == -32600 &&
            (error.reason == "no rollout found for thread id " + id || error.reason == "thread not found: " + id) {
            guard let row else { return .missing }
            guard CodexQueueTransport.isLoadedRoot(row, cwd: entry.cwd), row["ephemeral"] as? Bool != true,
                  (row["preview"] as? String ?? "").isEmpty else { throw error }
            // Naming an empty thread makes Codex write its own resumable
            // record, even before its first turn. It sends no model request.
            let existing = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = existing.flatMap { $0.isEmpty ? nil : $0 } ?? entry.title
            _ = try request("thread/name/set", ["threadId": id, "name": title.isEmpty ? "Codex" : title])
            try resume()
        }
        return .ready
    }

    package static func inspect(_ entry: TerminalProfileEntry) throws -> Status {
        try inspect(entry, verifyResume: false)
    }

    static func inspect(_ entry: TerminalProfileEntry, verifyResume: Bool) throws -> Status {
        let home = try CodexAccountTransitionTarget.canonicalHome(entry.providerHome ?? NSHomeDirectory() + "/.codex")
        let connection = try CodexQueueConnection(home: home, requestScopedDeadline: true)
        return try check(entry, verifyResume: verifyResume) { try connection.request($0, $1, classifyError: true) }
    }

    package static func replacement(for entry: TerminalProfileEntry, request: Request) throws -> String {
        var params: JSONObject = ["cwd": entry.cwd]
        if let settings = try entry.executionSettings?.validated(agent: "codex") {
            if let model = settings.model { params["model"] = model }
            if let tier = settings.serviceTier { params["serviceTier"] = tier }
            if let effort = settings.reasoningEffort { params["config"] = ["model_reasoning_effort": effort] }
        }
        let result = try request("thread/start", params)
        guard let row = result["thread"] as? JSONObject, let id = row["id"] as? String,
              UUID(uuidString: id) != nil, id != entry.conversationID, let cwd = row["cwd"] as? String,
              TerminalProfileSlots.sameDirectory(cwd, entry.cwd) else {
            throw AppError.message("새로 복구한 Codex 대화의 ID를 확인하지 못했습니다.")
        }
        var fresh = entry
        fresh.conversationID = id
        guard try check(fresh, request: request) == .ready else {
            throw AppError.message("새 Codex 대화의 복원 기록을 확인하지 못했습니다.")
        }
        return id
    }

    package static func preflight(_ entry: TerminalProfileEntry, read: (TerminalProfileEntry) throws -> Status = inspect,
                          pause: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) throws -> Status {
        for delay in [0.2, 0.6] {
            try Task.checkCancellation()
            do {
                if try read(entry) == .ready { return .ready }
            } catch is CodexControlConnectionError {
                try Task.checkCancellation()
            } catch let error as RemoteHTTPError where error.message == CodexQueueTransport.unavailableMessage {
                try Task.checkCancellation()
            } catch let error as CodexControlRPCError where error.code == -32001 ||
                error.reason.lowercased().contains("database is locked") || error.reason.lowercased().contains("database is busy") {
                // Retry a transient server or database failure from a fresh connection.
            }
            pause(delay)
        }
        try Task.checkCancellation()
        return try read(entry)
    }
}

extension TerminalProfileStore {
    public func recoverMissingCodexConversation(_ entry: TerminalProfileEntry, profileID: UUID,
                                                allowNewConversation: Bool) throws -> TerminalProfileEntry {
        guard allowNewConversation else { throw CodexProfileResume.missing(entry) }
        let home = try CodexAccountTransitionTarget.canonicalHome(entry.providerHome ?? NSHomeDirectory() + "/.codex")
        return try recoverMissing(entry, profileID: profileID) { original in
            let connection = try CodexQueueConnection(home: home, requestScopedDeadline: true)
            let request: CodexProfileResume.Request = { try connection.request($0, $1, classifyError: true) }
            // The original may have finished persisting since the restore preflight.
            if try CodexProfileResume.check(original, verifyResume: true, request: request) == .ready { return original.conversationID }
            return try CodexProfileResume.replacement(for: original, request: request)
        }
    }

    /// Re-read under the profile lock so retries and concurrent restorers use
    /// one replacement, and unrelated edits to the profile survive recovery.
    package func recoverMissing(_ original: TerminalProfileEntry, profileID: UUID,
                        makeReplacement: (TerminalProfileEntry) throws -> String) throws -> TerminalProfileEntry {
        try withWriteLock {
            var profile = try Self.decode(Self.read(file(profileID)))
            guard profile.id == profileID, let i = profile.entries.firstIndex(where: { $0.id == original.id }),
                  profile.entries[i].agent == "codex", profile.entries[i].cwd == original.cwd,
                  profile.entries[i].providerHome == original.providerHome else { throw AppError.message("복원할 프로필 항목이 바뀌었습니다.") }
            if profile.entries[i].recoveredFromConversationID == original.conversationID,
               profile.entries[i].conversationID != original.conversationID { return profile.entries[i] }
            guard profile.entries[i].conversationID == original.conversationID else { throw AppError.message("프로필의 대화 ID가 갱신되었습니다. 다시 복원해주세요.") }
            let id = try makeReplacement(profile.entries[i])
            if id == original.conversationID { return profile.entries[i] }
            profile.entries[i].conversationID = id
            profile.entries[i].recoveredFromConversationID = original.conversationID
            profile.entries[i].clearedConversationID = nil
            if let groups = profile.groups { profile.groups = TerminalProfileGroup.selecting(groups, entries: profile.entries) }
            profile.savedAt = Date()
            _ = try saveLocked(profile)
            return profile.entries[i]
        }
    }
}
