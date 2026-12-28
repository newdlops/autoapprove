import Foundation
import Darwin

extension TerminalProfileStore {
    public static let didAutosave = Notification.Name("AutoApprove.terminalProfileDidAutosave")

    private var autosaveSelectionFile: URL { directory.appendingPathComponent(".clear-autosave.json") }

    private struct Selection: Codable {
        var id: UUID
        var enabledAt: Date
    }

    func withWriteLock<T>(_ body: () throws -> T) throws -> T {
        try prepare()
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }

    private func selection() throws -> Selection? {
        var info = stat()
        if lstat(autosaveSelectionFile.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try JSONDecoder().decode(Selection.self, from: Self.read(autosaveSelectionFile))
    }

    public func autosaveProfileID() throws -> UUID? {
        guard let id = try selection()?.id, FileManager.default.fileExists(atPath: file(id).path) else { return nil }
        return id
    }

    public func selectAutosaveProfile(_ id: UUID?) throws {
        try withWriteLock {
            if let id {
                guard try Self.decode(Self.read(file(id))).id == id else { throw AppError.message("저장할 프로필을 다시 선택해주세요.") }
                if try selection()?.id != id {
                    try Self.write(JSONEncoder().encode(Selection(id: id, enabledAt: Date())), to: autosaveSelectionFile)
                }
            } else if unlink(autosaveSelectionFile.path) != 0 && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    public func trashProfile(_ id: UUID) throws {
        try withWriteLock {
            _ = try FileManager.default.trashItem(at: file(id), resultingItemURL: nil)
            if try selection()?.id == id, unlink(autosaveSelectionFile.path) != 0 && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    /// Consume a confirmed change of conversation in one terminal. Unrelated profile
    /// metadata, including the user's tab layout and explicit effort override, stays in place.
    @discardableResult
    package func autosaveAfterClear(_ live: SessionGroupLiveSession, previousIDs: [String],
                                   groupID: UUID? = nil, memberID: UUID? = nil, occurredAt: Date = Date(),
                                   settings readSettings: (SessionGroupLiveSession) -> TerminalProfileExecutionSettings? = TerminalProfileExecutionSettingsReader.read) throws -> Bool {
        guard let next = live.conversationID.flatMap(UUID.init(uuidString:)), !live.providerIdentityAmbiguous,
              live.session.terminal == .terminal || live.session.terminal == .iterm,
              let initial = try selection(), initial.enabledAt <= occurredAt else { return false }
        let prior = Set(previousIDs.compactMap(UUID.init(uuidString:))).subtracting([next])
        guard !prior.isEmpty else { return false }
        var clearedEntry: TerminalProfileEntry?
        let changed = try withWriteLock {
            guard let active = try selection(), active.id == initial.id, active.enabledAt <= occurredAt, FileManager.default.fileExists(atPath: file(initial.id).path) else { return false }
            var profile = try Self.decode(Self.read(file(initial.id)))
            guard profile.id == initial.id else { throw AppError.message("자동저장 프로필의 파일과 ID가 일치하지 않습니다.") }
            let links = profile.groups?.first { $0.group.id == groupID }?.links.filter { $0.memberID == memberID } ?? []
            let indices = profile.entries.indices.filter { index in
                let entry = profile.entries[index]
                guard let old = UUID(uuidString: entry.conversationID), old != next,
                      entry.agent == live.session.agent.rawValue,
                      entry.cwd == live.workingDirectory || prior.contains(old),
                      entry.host == (live.session.terminal == .terminal ? .terminal : .iterm),
                      TerminalProfileGroup.normalizedHome(entry.providerHome, agent: entry.agent) ==
                      TerminalProfileGroup.normalizedHome(live.providerHome, agent: entry.agent) else { return false }
                return links.isEmpty ? prior.contains(old) : links.contains { $0.entryID == entry.id }
            }
            guard indices.count == 1, let i = indices.first else { return false }
            profile.entries[i].cwd = live.workingDirectory
            profile.entries[i].conversationID = next.uuidString.lowercased()
            if live.session.agent == .codex { profile.entries[i].clearedConversationID = profile.entries[i].conversationID }
            if let observed = readSettings(live) {
                var settings = profile.entries[i].executionSettings ?? .init()
                settings.model = observed.model ?? settings.model
                if profile.entries[i].usesProfileReasoningEffort != true {
                    settings.reasoningEffort = observed.reasoningEffort ?? settings.reasoningEffort
                }
                settings.serviceTier = observed.serviceTier ?? settings.serviceTier
                profile.entries[i].executionSettings = settings
                profile.schema = 4
            }
            if let groups = profile.groups { profile.groups = TerminalProfileGroup.selecting(groups, entries: profile.entries) }
            profile.savedAt = Date()
            _ = try saveLocked(profile)
            if profile.entries[i].agent == "codex" { clearedEntry = profile.entries[i] }
            return true
        }
        if changed { NotificationCenter.default.post(name: Self.didAutosave, object: directory.standardizedFileURL.path) }
        if let entry = clearedEntry,
           CodexQueueTransport.isAvailable(home: entry.providerHome ?? NSHomeDirectory() + "/.codex") {
            _ = try CodexProfileResume.preflight(entry)
        }
        return changed
    }
}
