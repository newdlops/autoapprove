import Foundation
import AutoApproveCore

extension ApprovalTests {
    func testCodexCommandScreenDeletionTargets() throws {
        let paths = AppPaths(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let engine = try ApprovalEngine(paths: paths, isolateByDefault: true)
        defer { engine.stop() }
        var session = AgentSession(id: "guard-screen", agent: .codex, pid: 880001, started: "fixture", tty: "/dev/fixture",
                                   cwd: "/private/tmp/fixture-project", terminal: .vscode)
        session.channel = .vscodeScreen
        engine.updateDiscovery([session], records: [])
        func dialog(_ body: String, reason: String = "Read /etc/hosts for comparison?") -> String {
            "Would you like to run the following command?\n\nEnvironment: local\nReason: " + reason +
            "\n\n  $ " + body + "\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\nPress enter to confirm or esc to cancel"
        }
        func risk(_ body: String) throws -> SystemCommandRisk? {
            engine.receiveScreen(sessionID: session.id, raw: dialog(body), generation: "fixture")
            let observed = engine.snapshot.sessions.first { $0.id == session.id }
            try expectEqual(observed?.phase, .approval, "The original complete prompt must be recognized")
            return observed?.systemCommandRisk
        }
        try expectNil(try risk("rm -rf wt/feat-a"))
        try expectNil(try risk("\n  printf fixture"))
        try expectEqual(try risk("\n  rm /System/Library/fixture")?.rule, .osPath)
        try expectEqual(try risk("\n  [… 15 lines] ⌃g view all")?.rule, .screenIncomplete)
        try expectEqual(try risk("\n  printf fixture\n$ printf second")?.rule, .screenIncomplete)
        try expectNil(try risk("printf fixture && rmdir\n  /private/tmp/fixture-download"))
        try expectNil(try risk("rm -rf '/private/tmp/fixture/My\n  App.app'"))
        try expectEqual(try risk("printf fixture && rmdir\n  /System/Library/fixture")?.rule, .osPath)
        try expectEqual(try risk("rm -rf '/Sys\n  tem/Library/fixture'")?.rule, .screenIncomplete)
        try expectEqual(try risk("rm -rf /private/tmp/fixture…")?.rule, .screenIncomplete)
        try expectEqual(try risk("rm -rf /private/tmp/fixture\n  [… 15 lines] ⌃g view all")?.rule, .screenIncomplete)
        try expectNil(try risk("printf harmless\n  [… 15 lines] ⌃g view all"))
        try expectEqual(try risk("rm /System/Library/fixture\n  [… 15 lines] ⌃g view all")?.rule, .osPath)
        let multiline = "printf 'removed'\nprintf 'fixture'"
        try expectEqual(CodexScreenCommand.command(in: dialog(multiline)), multiline)
        try expectNil(CodexScreenCommand.command(in: "Reason: fixture\n$ rm old"))
    }
}
