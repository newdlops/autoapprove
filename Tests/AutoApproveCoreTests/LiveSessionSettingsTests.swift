import Foundation
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif
import TerminalInputSupport

private let claudeIdle = "─────────\n❯ \n─────────\n? for shortcuts"
private func agyIdle(_ model: String) -> String {
    "─────────\n>\n─────────\n" + model + " | ~/example | Ctx 10%"
}

extension ApprovalTests {
    func testLiveSettingsPlan() throws {
        let catalog = SessionRestartModelChoice.agyModels("""
        gemini-4-neon-low\tGemini Neon (Low)
        gemini-4-neon-high\tGemini Neon (High)
        gemini-pro-orchestrator\tOrchestrator (Carbon)
        """)
        try expectEqual(try LiveSessionSetting.plan(.init(model: "gemini-4-neon-low", reasoningEffort: "high"),
            agent: .agy, choices: catalog).map(\.command), ["/model gemini-4-neon-high"])
        try expectEqual(try LiveSessionSetting.plan(.init(reasoningEffort: "max"), agent: .agy).map(\.command), ["/effort max"])
        try expectEqual(try LiveSessionSetting.plan(.init(serviceTier: "priority"), agent: .claude).map(\.command), ["/fast on"])
        for id in ["gemini-4-neon-low", "gemini-pro-orchestrator"] {
            try expectThrows(try LiveSessionSetting.plan(.init(model: id, reasoningEffort: "max"), agent: .agy, choices: catalog))
        }
        for id in ["opus now", "/exit", "opus\r/clear", "opus\n", "x\u{1b}"] {
            try expectThrows(try LiveSessionSetting.plan(.init(model: id), agent: .claude))
        }
        try expectThrows(try LiveSessionSetting.plan(.init(model: "opus", serviceTier: "priority"), agent: .agy))
        try expectThrows(try LiveSessionSetting.plan(.init(model: "opus", serviceTier: "ultrafast"), agent: .claude))
        try expectThrows(try LiveSessionSetting.plan(.init(model: "sonnet"), agent: .codex))
    }

    func testLiveSettingsReceipts() throws {
        for prompt in ["> Plan mode: research & plan only (shift+tab to cycle)",
                       "> Accept-edits mode: file edits auto-approved (shift+tab to cycle)"] {
            let idle = agyIdle("Gemini Neon (Low)").replacingOccurrences(of: "\n>\n", with: "\n" + prompt + "\n")
            try expect(LiveSessionSetting.emptyAgyComposer(idle))
            try expect(!LiveSessionSetting.emptyAgyComposer(idle.replacingOccurrences(of: prompt, with: prompt + " draft")))
        }
        let command = LiveSessionSetting.model("opus")
        let reply = "❯ /model opus\n⎿  Set model to Opus 5.6 and saved as your default for new sessions\n"
        let old = reply + claudeIdle
        try expectNil(try command.receipt(agent: .claude, before: old, after: old + "\nother status", at: Date()))
        try expectNil(try command.receipt(agent: .claude, before: old, after: old + "\n❯ /model opus", at: Date()))
        try expectNil(try command.receipt(agent: .claude, before: old, after: reply + "⎿ Set model to Sonnet 5.6\n" + claudeIdle, at: Date()))
        try expectEqual(try command.receipt(agent: .claude, before: old, after: reply + old, at: Date())?.model, "claude-opus-5-6")
        try expectThrows(try command.receipt(agent: .claude, before: old, after: "⎿ Network error · model not changed\n" + claudeIdle, at: Date()))
        try expectThrows(try LiveSessionSetting.fast(true).receipt(agent: .claude, before: old,
            after: "⎿ Fast mode unavailable: Fast mode is currently unavailable\n" + claudeIdle, at: Date()))
        try expectEqual(try LiveSessionSetting.fast(true).receipt(agent: .claude, before: old,
            after: "⎿ Fast mode ON\n" + claudeIdle, at: Date())?.serviceTier, "priority")
        let high = LiveSessionSetting.effort("high")
        try expectNil(try high.receipt(agent: .agy, before: agyIdle("Gemini Neon (Low)"), after: agyIdle("Gemini Carbon (High)"), at: Date()))
        try expectEqual(try high.receipt(agent: .agy, before: agyIdle("Gemini Helium (Low)"),
            after: agyIdle("Gemini Helium (High)"), at: Date())?.model, "gemini-helium-high")
        try expectEqual(try LiveSessionSetting.model("gemini-4-neon-low").receipt(agent: .agy, before: agyIdle("Gemini Neon (Low)"),
            after: "Model already set to Gemini Neon (Low)\n" + agyIdle("Gemini Neon (Low)"), at: Date())?.model, "gemini-4-neon-low")
    }

    @MainActor func testLiveSettingsInOriginalTab() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("""
        105441 1 fixture441 105441 105441 Wed Oct 28 12:00:00 2026 /fixture/claude
        105442 1 fixture442 105442 105442 Wed Oct 28 12:00:00 2026 /fixture/agy
        """)
        let writer = GroupTerminalWriter()
        let targets = records.map { record -> AgentSession in
            var session = AgentSession(id: record.key, agent: record.agent!, pid: record.pid, started: record.started,
                                       tty: "/dev/" + record.tty, cwd: "/fixture", terminal: .terminal)
            session.phase = .idle
            writer.show(session.agent == .claude ? claudeIdle : agyIdle("Gemini Neon (Low)"), on: session.tty)
            return session
        }
        var adapter = ScreenHostAdapter(screens: { rows in
            .init(screens: rows.map { .init(tty: $0.tty, contents: writer.screen($0.tty)) })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
        adapter.backgroundInput = { target, before, agent, input in
            guard target.sourcePID != nil, before == writer.screen(target.tty), input.kind == .submit else { return .screenChanged }
            let result: String
            switch (agent, input.text) {
            case (.claude, "/model opus"): result = "⎿ Set model to Opus 5.6 and saved as your default for new sessions"
            case (.claude, "/effort high"): result = "⎿ Set effort level to high (saved as your default for new sessions): Comprehensive"
            case (.claude, "/fast off"): result = "⎿ Fast mode OFF"
            case (.claude, "/fast on"): result = "⎿ Fast mode unavailable: Fast mode is currently unavailable"
            case (.agy, "/model gemini-helium-low"): result = agyIdle("Gemini Helium (Low)")
            case (.agy, "/effort high"): result = agyIdle("Gemini Helium (High)")
            default: return .screenChanged
            }
            writer.show(agent == .claude ? "❯ \(input.text)\n\(result)\n" + claudeIdle : result, on: target.tty)
            return writer.send(target, input)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = .current; formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let start = UInt64(formatter.date(from: records[0].started)!.timeIntervalSince1970)
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { records }, screenAdapters: [.terminal: adapter], terminalInputIdentity: { pid in
                .init(pid: pid, processGroup: pid, uid: getuid(), effectiveUID: geteuid(), device: 42, startSeconds: start, startMicroseconds: 1)
            }, groupModelSettingsReader: { _ in .init(model: "old", reasoningEffort: "low", source: "session_launch_arguments", recordedAt: .distantPast) },
            isolateByDefault: true, nativeKeyboardActivity: .inactive)
        defer { engine.stop() }
        engine.processTerminator = { _ in false }
        engine.updateDiscovery(targets, records: records)
        await engine.connectScreenHost(.terminal)
        #if DEBUG
        for target in targets { engine.sessions[target.id]?.phase = .idle }
        #endif
        let live = try await engine.modelDisplaySessions()
        guard let claude = live.first(where: { $0.session.agent == .claude }),
              let agy = live.first(where: { $0.session.agent == .agy }) else { throw AppError.message("Missing idle fixture") }
        try await engine.applyLiveModelSettings(claude, settings: .init(model: "opus", reasoningEffort: "high", serviceTier: "default"))
        try await engine.applyLiveModelSettings(agy, settings: .init(model: "gemini-helium-low", reasoningEffort: "high"))
        let values = await engine.displayModelSettings(live)
        try expectEqual(values[claude.id]?.model, "claude-opus-5-6")
        try expectEqual(values[claude.id]?.reasoningEffort, "high")
        try expectEqual(values[claude.id]?.serviceTier, "default")
        try expectEqual(values[agy.id]?.model, "gemini-helium-high")
        try expectEqual(writer.writes(to: claude.session.tty), ["/model opus\r", "/effort high\r", "/fast off\r"])
        try expectEqual(writer.writes(to: agy.session.tty), ["/model gemini-helium-low\r", "/effort high\r"])
        do {
            try await engine.applyLiveModelSettings(claude, settings: .init(reasoningEffort: "high", serviceTier: "priority"))
            throw AppError.message("Unconfirmed speed reported success")
        } catch { try expect(error.localizedDescription.contains("추론 수준 적용 완료"), error.localizedDescription) }
        let count = writer.writes.count
        for draft in ["─────────\n❯ unfinished\n─────────\n? for shortcuts", "Would you like to proceed?\n❯ 1. Yes\n  2. No"] {
            writer.show(draft, on: claude.session.tty)
            do { try await engine.applyLiveModelSettings(claude, settings: .init(model: "opus")) }
            catch { continue }
            throw AppError.message("Accepted an occupied composer")
        }
        var changed = agy
        changed.conversationID = UUID().uuidString
        do {
            try await engine.applyLiveModelSettings(changed, settings: .init(reasoningEffort: "high"))
            throw AppError.message("Accepted a different conversation")
        } catch { try expect(error.localizedDescription.contains("대화"), error.localizedDescription) }
        try expectEqual(writer.writes.count, count)
        #if DEBUG
        engine.sessions[agy.id]?.phase = .working
        do {
            try await engine.applyLiveModelSettings(agy, settings: .init(reasoningEffort: "low"))
            throw AppError.message("Accepted a working session")
        } catch { try expect(error.localizedDescription.contains("대기"), error.localizedDescription) }
        engine.sessions[agy.id]?.phase = .idle
        engine.sessions[agy.id]?.pendingInTerminal = true
        do {
            try await engine.applyLiveModelSettings(agy, settings: .init(reasoningEffort: "low"))
            throw AppError.message("Accepted a pending approval")
        } catch { try expect(error.localizedDescription.contains("대기"), error.localizedDescription) }
        try expectEqual(writer.writes.count, count)
        #endif
        try expectNil(engine.snapshot.sessionRestart)
    }
}
