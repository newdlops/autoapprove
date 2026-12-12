import Foundation
@testable import AutoApproveCore

@main struct ResumedSettingsCheck {
    @MainActor static func main() async {
        do { try await check() }
        catch { print("FAIL", error); exit(1) }
    }

    @MainActor static func check() async throws {
        let args = CommandLine.arguments
        guard args.count == 5, args[1].hasPrefix("/private/tmp/aa-resumed-"),
              let pid = Int32(args[2]), let serverPID = Int32(args[3]) else { throw AppError.message("Owned fixture required") }
        let root = args[1], home = try CodexAccountTransitionTarget.canonicalHome(root + "/home")
        let connection = try CodexQueueConnection(home: home, requestScopedDeadline: true)
        guard try connection.peerProcessID() == serverPID, try CodexAccountTransitionTarget.canonicalHome(connection.initializedHome ?? "") == home,
              try connection.request("account/read", ["refreshToken": false])["account"] is NSNull else {
            throw AppError.message("Expected an isolated anonymous server")
        }
        let records = try ProcessDiscovery.read(pid: pid)
        _ = try CodexOfficialExecutable.verifyServer(connection)
        guard CodexServerLocation.connectedHome(pid: pid, hints: [home], peerPID: serverPID) == home else {
            throw AppError.message("Missing reciprocal PTY connection")
        }
        guard let record = records.first, record.agent == .codex, CodexServerLocation.executable(record) == nil,
              CodexServerLocation.observedExecutable(record) == nil else { throw AppError.message("Expected an unlinked PTY client") }
        let targets = try await CodexAccountTransitionTarget.discover(records)
        let diagnostics = try await CodexAccountTransitionTarget.diagnosticTargets(records: records, environments: [pid: ["CODEX_HOME": home]])
        if args[4] == "--reject" {
            guard targets.isEmpty, diagnostics.isEmpty else { throw AppError.message("Untrusted managed CLI accepted") }
            print("PASS non-Codex replacement rejected")
            return
        }
        guard targets.count == 1, targets == diagnostics, targets[0].home == home, targets[0].executable == args[4],
              targets[0].witnesses.map(\.pid) == [pid] else { throw AppError.message("Missing verified replacement for the unlinked client") }
        var stale = record
        stale.started = "Mon Jan 1 00:00:00 2001"
        guard try await CodexAccountTransitionTarget.discover([stale]).isEmpty else { throw AppError.message("Reused PID accepted") }
        var moved = record
        moved.tty += "-changed"
        guard try await CodexAccountTransitionTarget.discover([moved]).isEmpty,
              try await CodexAccountTransitionTarget.diagnosticTargets(records: records, environments: [pid: ["CODEX_HOME": root]]).isEmpty else {
            throw AppError.message("Another terminal or home accepted")
        }

        let prefix = String(repeating: "한", count: 45)
        func makeThread(_ suffix: String) throws -> String {
            let result = try connection.request("thread/start", ["cwd": root, "ephemeral": false, "sandbox": "read-only"])
            guard let thread = result["thread"] as? JSONObject, let id = thread["id"] as? String else {
                throw AppError.message("Missing fixture thread")
            }
            _ = try connection.request("thread/name/set", ["threadId": id, "name": prefix + suffix])
            return id
        }
        let id = try makeThread("first")
        let title = "⠸ " + prefix + "... | " + URL(fileURLWithPath: root).lastPathComponent
        let session = AgentSession(id: record.key, agent: .codex, pid: pid, started: record.started,
                                   tty: "/dev/" + record.tty, cwd: root, terminal: .terminal)
        var adapter = ScreenHostAdapter(screens: { targets in
            .init(screens: targets.map { .init(tty: $0.tty, contents: "Codex\n› unfinished draft\n ? for shortcuts", title: title) })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in fatalError("Unexpected focus") },
           input: { _,_,_,_ in fatalError("Unexpected input") })
        adapter.canNavigateStatusModal = { _ in false }
        adapter.backgroundInput = { _,_,_,_ in fatalError("Unexpected background input") }
        let paths = AppPaths(directory: URL(fileURLWithPath: root + "/app"))
        let engine = try ApprovalEngine(paths: paths, processReader: { records }, screenAdapters: [.terminal: adapter],
            codexGroupReader: { _ in nil }, codexGroupEnvironment: { _ in ["CODEX_HOME": home] }, isolateByDefault: true)
        defer { engine.stop() }
        engine.processArgumentsReader = { _ in ["codex", "resume", id] }
        engine.updateDiscovery([session], records: records)
        await engine.connectScreenHost(.terminal)
        let raw = try await engine.readSessionGroupSessions(reconcile: false)
        let window = WindowViewUpdates()
        let member = SessionGroupLiveSession(session: session, conversationID: id, providerHome: home).member
        await window.refreshModels(engine)
        guard raw.count == 1, raw.first?.conversationID == nil, engine.groupStatusIdentities.isEmpty,
              window.displayValue(session.id)?.source == "codex_thread_read" else {
            throw AppError.message("Expected read-only display lookup on a tab without a footer")
        }
        let options = try await engine.codexModelOptions(session.id)
        guard options.threadID == id, let original = options.currentModel,
              window.displayValue(session.id)?.model == original, window.modelLabel(member).contains(original),
              let other = options.models.first(where: { $0.id != original && !$0.efforts.isEmpty }), let effort = other.efforts.first else {
            throw AppError.message("No alternative model on the selected thread")
        }
        let updated = try await engine.applyCodexModelSettings(session.id, expected: options, model: other.id,
                                                               effort: effort, speed: nil)
        guard updated.currentModel == other.id, updated.currentEffort == effort, updated.threadID == id else {
            throw AppError.message("Model or reasoning effort did not change")
        }
        await window.refreshModels(engine, sessions: raw)
        engine.recordScreenModel("› draft\n\(original) low fast · /project", session: session, host: .terminal, at: Date())
        guard let footer = engine.recentScreenModel(session.id), footer.model == original,
              window.displayValue(session.id)?.model == other.id, window.displayValue(session.id)?.reasoningEffort == effort,
              window.compactModelLabel(session).hasPrefix(other.id + " · "), window.modelLabel(session).hasPrefix(other.id + " · "),
              window.modelLabel(member).hasPrefix(other.id + " · "), engine.groupStatusIdentities.isEmpty else {
            throw AppError.message("Stale footer displaced current list, detail or group settings")
        }
        let live = SessionGroupModelSettings(model: other.id, reasoningEffort: nil, source: "codex_thread_read")
        let matching = SessionGroupModelSettings(model: other.id, reasoningEffort: effort, source: "codex_terminal_footer")
        guard live.mergingDisplay(footer) == live, live.mergingDisplay(matching).reasoningEffort == effort,
              WindowViewUpdates.currentSetting([original], expectedCount: 1) == original,
              WindowViewUpdates.currentSetting([original, original], expectedCount: 2) == original,
              WindowViewUpdates.currentSetting([original, other.id], expectedCount: 2) == "여러 값",
              WindowViewUpdates.currentSetting([original, nil], expectedCount: 2) == nil,
              WindowViewUpdates.currentSetting([original], expectedCount: 2) == nil,
              WindowViewUpdates.currentSetting([], expectedCount: 0) == nil else {
            throw AppError.message("Incorrect missing field or batch selection fallback")
        }
        engine.invalidatedGroupConversationIDs[session.id] = [UUID(uuidString: id)!]
        guard try await engine.modelDisplaySessions(raw).first?.conversationID == nil else {
            throw AppError.message("Invalidated conversation revived for display")
        }
        engine.invalidatedGroupConversationIDs[session.id] = nil
        func model(_ id: String) throws -> String {
            let result = try connection.request("thread/read", ["threadId": id, "includeTurns": false])
            guard let row = result["thread"] as? JSONObject, row["id"] as? String == id, let model = row["model"] as? String else {
                throw AppError.message("Missing fixture model")
            }
            return model
        }
        let second = try makeThread("second")
        let secondBefore = try model(second)
        guard try await engine.modelDisplaySessions(raw).first?.conversationID == nil else {
            throw AppError.message("Guessed a conversation for an ambiguous tab")
        }
        var rejected = false
        do {
            _ = try await engine.applyCodexModelSettings(session.id, expected: updated, model: original, effort: nil, speed: nil)
        } catch is AppError { rejected = true }
        guard rejected, try model(id) == other.id, try model(second) == secondBefore else {
            throw AppError.message("Ambiguous abbreviated title accepted")
        }
        print("PASS unlinked client discovery, stale PID/TTY/home rejection, resumed model and effort update, ambiguous tab refusal")
        print("PASS model display without footer, stale repaint, list/detail/group, batch values and invalidated ID")
    }
}
