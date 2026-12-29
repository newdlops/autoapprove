import Foundation
@testable import AutoApproveCore

/// Owned PTY only. The screen adapter fails the test on any attempted input.
@main struct RootApprovalCheck {
    @MainActor static func main() async throws {
        let home = try CodexAccountTransitionTarget.canonicalHome(CommandLine.arguments[1])
        let pid = Int32(CommandLine.arguments[2])!
        let id = UUID(uuidString: CommandLine.arguments[3])!
        let cwd = CommandLine.arguments[4]
        let named = CommandLine.arguments[5] == "named"
        let count = Int(CommandLine.arguments[6])!
        guard let record = try ProcessDiscovery.read(pid: pid).first(where: { $0.pid == pid && $0.agent == .codex && $0.isForeground }),
              CodexServerLocation.connectedHome(pid: pid, hints: [home]) == home else { throw AppError.message("Missing test PTY") }
        let root = URL(fileURLWithPath: home).deletingLastPathComponent()
        let adapter = ScreenHostAdapter(screens: { _ in fatalError("Unexpected screen read") },
                                        approve: { _, _, _ in fatalError("Unexpected terminal approval") },
                                        reveal: { _ in fatalError("Unexpected focus change") })
        let keyboard = NativeKeyboardActivity(idleSeconds: { 60 }, frontmostBundle: { "test.background" })
        let engine = try ApprovalEngine(paths: .init(directory: root.appendingPathComponent("monitor")),
                                        processReader: { [record] }, screenAdapters: [.terminal: adapter],
                                        isolateByDefault: true, nativeKeyboardActivity: keyboard)
        defer { engine.stop() }
        var session = AgentSession(id: record.key, agent: .codex, pid: pid, started: record.started,
                                   tty: "/dev/" + record.tty, cwd: root.path, terminal: .terminal)
        session.automatic = true
        session.phase = .working
        session.channel = .terminalScreen
        if named {
            session.terminalTitle = "Fixture | " + URL(fileURLWithPath: cwd).lastPathComponent
        } else {
            session.codexApprovalBinding = CodexApprovalBinding(threadID: id.uuidString.lowercased(), title: "isolated")
        }
        engine.sessions[session.id] = session
        engine.screenConnections[.terminal] = .init(enabled: true)
        engine.codexDirectories[session.id] = .init(tty: session.tty, terminal: .terminal, tab: nil, home: home, id: id, cwd: cwd)
        guard let target = engine.statusTarget(session).flatMap(engine.daemonTarget) else { throw AppError.message("Missing proof") }
        let client = engine.codexApprovalDaemon
        let start = Date()
        let duplicate = CodexDaemonTarget(session: "unrelated", pid: pid, tty: session.tty, home: home,
            thread: target.thread, cwd: cwd, title: nil, bound: true)
        client.update([target, duplicate], engine: engine)
        guard client.diagnostics["targets"] as? Int == 0 else { throw AppError.message("Ambiguous owner") }
        let observer = CodexStatusObserver()
        defer { observer.update([], engine: engine) }
        if count > 1, let source = engine.statusTarget(session) {
            observer.update([source], engine: engine)
            while observer.diagnostics["verifiedTargets"] as? Int != 1 {
                guard Date().timeIntervalSince(start) < 5 else { throw AppError.message("Missing live status observer") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        // For the named case there is no app refresh or observer wake. Only the worker's
        // timer can recover after this simulated in-progress input is released.
        if named { engine.remoteInputSessions.insert(session.id) }
        client.update([target], engine: engine)
        while Date().timeIntervalSince(start) < 15 {
            let stats = client.diagnostics
            if stats["inFlight"] as? Int == 0 {
                if named, stats["held"] as? Int == 1, stats["requests"] as? Int == 1 {
                    engine.remoteInputSessions.remove(session.id)
                    try await Task.sleep(for: .milliseconds(40))
                    continue
                }
                if count > 1, stats["confirmed"] as? Int == 1, Date().timeIntervalSince(start) < 10 {
                    try await Task.sleep(for: .milliseconds(20))
                    continue
                }
                print(String(decoding: try JSONSerialization.data(withJSONObject: stats), as: UTF8.self))
                fflush(stdout)
                guard stats["confirmed"] as? Int == count, stats["requests"] as? Int == count + (named ? 1 : 0),
                      !engine.automaticInputBusy(session.id), client.deferScreen(session.id) else { exit(2) }
                client.update([], engine: engine)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AppError.message("No response from test helper")
    }
}
