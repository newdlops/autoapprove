import AppKit
import AutoApproveCore
import Darwin

/// The helper runs as a harmless foreground job in its own, newly created tab.
@main struct TerminalBackgroundLiveCheck {
    static let fileManager = FileManager.default
    static let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    static let response = root.appendingPathComponent("reply")
    static let frame = """
    Field 1/1
    Allow the autoapprove MCP server to run tool "get_session_groups"?

    › 1. Allow                 Run the tool and continue
      2. Allow for this session
      3. Always allow
      4. Cancel
    enter to submit | esc to cancel
    """

    static func terminal(_ body: String, _ args: [String] = []) throws -> String {
        let script = "function run(args){const app=Application('com.apple.Terminal');" + body + "}"
        let result = try CommandRunner.run("/usr/bin/osascript", ["-l", "JavaScript", "-e", script] + args, timeout: 15)
        guard result.status == 0 else { throw AppError.message(result.error) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func fakeApproval() throws {
        var saved = termios()
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { throw AppError.message("Expected a terminal") }
        var raw = saved
        cfmakeraw(&raw)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { throw AppError.message("Could not read raw input") }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
        let rendered = "\u{1b}[2J\u{1b}[H" + frame.replacingOccurrences(of: "\n", with: "\r\n")
        FileHandle.standardOutput.write(Data(rendered.utf8))
        var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 32)
        guard poll(&fd, 1, 30_000) > 0 else { return }
        let count = read(STDIN_FILENO, &bytes, bytes.count)
        guard count > 0 else { return }
        try Data(bytes.prefix(count)).write(to: response)
    }

    static func check() throws {
        let terminalApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first
        guard let terminalApp else { throw AppError.message("Run with Terminal open in the background") }
        let idleDeadline = ProcessInfo.processInfo.systemUptime + 30
        while terminalApp.isActive && ProcessInfo.processInfo.systemUptime < idleDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        guard !terminalApp.isActive else { throw AppError.message("Terminal was in use") }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let addresses = try terminal("return JSON.stringify(app.windows.tabs.tty().flat())")
        let original = Set(try JSONDecoder().decode([String].self, from: Data(addresses.utf8)))
        var owned: [String] = []
        func closeOwned() throws {
            guard !owned.isEmpty else { return }
            let value = try terminal("""
                const owned=new Set(args), ids=app.windows.id(), groups=app.windows.tabs.tty();
                if(JSON.stringify(ids)!==JSON.stringify(app.windows.id()))return 'changed';
                for(let i=0;i<ids.length;i++){
                  if(!Array.isArray(groups[i])||!groups[i].some(tty=>owned.has(tty)))continue;
                  const id=ids[i], w=app.windows.byId(id), ttys=w.tabs.tty();
                  if(!ttys.length||ttys.some(tty=>!owned.has(tty))||app.frontmost()&&app.windows[0].id()===id)return 'in use';
                  if(w.tabs().some(t=>t.busy()||t.processes().some(p=>!/^(login|-?zsh|-?bash|sh|fish)$/.test(p))))return 'busy';
                  w.close({saving:'no'});
                }
                return 'closed';
                """, owned)
            guard value == "closed" else { throw AppError.message("Owned window still in use") }
        }
        var failure: Error?
        do {
            let anchorFile = root.appendingPathComponent("anchor-tty")
            let identify = "/usr/bin/tty > " + HookInstaller.quote(anchorFile.path)
            _ = try terminal("if(app.frontmost())throw Error('Terminal in use');app.doScript(args[0]);", [identify])
            let shellDeadline = ProcessInfo.processInfo.systemUptime + 30
            while !fileManager.fileExists(atPath: anchorFile.path) && ProcessInfo.processInfo.systemUptime < shellDeadline {
                Thread.sleep(forTimeInterval: 0.15)
            }
            let anchor = try String(contentsOf: anchorFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard TerminalProfileLauncher.validTTY(anchor), !original.contains(anchor) else {
                throw AppError.message("Expected a newly created anchor tty")
            }
            owned.append(anchor)
            guard let window = try TerminalAdapter.windowMetadata(tty: anchor)?.windowID else {
                throw AppError.message("Could not identify the disposable window")
            }
            var addedWindow: UInt32?
            let tty = try TerminalProfileTabOpener.openForProfile(anchorTTY: anchor, settingsName: nil, expectedWindowID: window) { added, id in
                if !original.contains(added), added != anchor {
                    owned.append(added)
                    addedWindow = id
                }
            }
            guard owned.count == 2, owned.last == tty, let addedWindow else { throw AppError.message("Expected a new tab in the owned window") }
            let start = HookInstaller.quote(CommandLine.arguments[0]) + " --prompt"
            _ = try terminal("""
                if(app.frontmost())throw Error('Terminal in use');
                const w=app.windows.byId(Number(args[0])), t=w.tabs.whose({tty:args[1]})()[0];
                if(!t||t.tty()!==args[1])throw Error('Fixture tab disappeared');
                app.doScript(args[2],{in:t});
                """, [String(addedWindow), tty, start])
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var delivered = false
            while ProcessInfo.processInfo.systemUptime < deadline && !delivered {
                let snapshot = try TerminalAdapter.screens(ttys: [tty], includeCursor: false, includeTitles: false, purpose: .validation)
                if let screen = snapshot.screens.first(where: { $0.tty == tty && $0.contents.contains("get_session_groups") }),
                   PromptDetector.detect(screen.contents, agent: .codex) != nil {
                    switch try TerminalAdapter.approve(tty: tty, expectedScreen: screen.contents, agent: .codex) {
                    case .sent: delivered = true
                    case .inputHeld: break
                    default: throw AppError.message("Isolated approval changed before delivery")
                    }
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            while delivered && !fileManager.fileExists(atPath: response.path) && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.08)
            }
            guard delivered, (try? Data(contentsOf: response)) == Data([13]),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == front else {
                throw AppError.message("One Return in the original background tab was expected")
            }
        } catch { failure = error }
        // A failed prompt exits on its own deadline. Close only our idle tabs.
        let cleanupLimit = ProcessInfo.processInfo.systemUptime + 32
        while true {
            do { try closeOwned(); break } catch {
                if ProcessInfo.processInfo.systemUptime >= cleanupLimit { throw error }
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
        if let failure { throw failure }
        print("PASS real Terminal created a tab and delivered one approval without changing focus")
    }

    static func main() {
        do {
            if CommandLine.arguments.dropFirst().first == "--prompt" { try fakeApproval() }
            else { try check() }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
