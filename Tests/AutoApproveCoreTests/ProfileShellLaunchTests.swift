import Foundation
import JavaScriptCore
import AutoApproveCore

extension ApprovalTests {
    func testProfileLauncherDeliversToBackgroundShell() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-shell-" + UUID().uuidString)
        let cwd = root.appendingPathComponent(String(repeating: "한글 '$PATH ", count: 9))
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\n/usr/bin/printf '%s\\n' \"$PWD\" \"$1\" \"$2\" >> delivered\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let entry = TerminalProfileEntry(title: "Fixture", agent: "claude", cwd: cwd.path, conversationID: UUID().uuidString.lowercased())
        let target = "/dev/ttys980"
        let finished = DispatchSemaphore(value: 0)
        let file = try TerminalProfileCommandFile(command:entry.resumeCommand())
        defer { file.withdraw() }
        let script = try TerminalProfileLauncher.script(entry,targetTTY:target,command:"",commandFile:file,existingWindowID:22)
        let reply = try AutomationIPC.shared.runInput(host:"Terminal",budget:3) {
            let body = script
            try expect(!body.contains(entry.cwd) && !body.contains(entry.conversationID))
            let context = JSContext()!
            let shell: @convention(block) (String) -> Bool = { input in
                guard input.hasPrefix(". "), input.utf8.count < 512 else { return false }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-f", "-c", input]
                process.environment = ["PATH": root.path + ":/usr/bin:/bin"]
                DispatchQueue.global().async {
                    do {
                        try AutomationIPC.shared.runInput(host: "Terminal", budget: 3, admissionWait: 3) {
                            try process.run()
                            process.waitUntilExit()
                            if process.terminationStatus == 0 { finished.signal() }
                        }
                    } catch { return }
                }
                return true
            }
            context.setObject(shell, forKeyedSubscript: "deliver" as NSString)
            context.evaluateScript("""
            const ObjC={import:()=>{}}, tty='/dev/ttys980';
            const tab={tty:()=>tty,processes:()=>['login','zsh'],busy:()=>false,contents:()=>'$ '};
            const $={CGEventSourceSecondsSinceLastEventType:()=>0, CGEventSourceFlagsState:()=>0};
            let front=22,active=true,writes=0;
            const win22={frontmost:()=>front===22,miniaturized:()=>false,tabs:()=>[tab],selectedTab:()=>({tty:()=>tty})};
            const win31={frontmost:()=>front===31,miniaturized:()=>false,tabs:()=>[{tty:()=>'/dev/ttys931'}],selectedTab:()=>({tty:()=>'/dev/ttys931'})};
            const windows=Object.assign(()=>front===31?[win31,win22]:[win22,win31],{id:()=>front===31?[31,22]:[22,31],tabs:{tty:()=>windows.id().map(id=>[id===22?tty:'/dev/ttys931'])},
              byId:id=>({id:()=>id,exists:()=>[22,31].includes(id),set index(value){if(value===1)front=id;},
                         tabs:{whose:query=>()=>id===22&&query.tty===tty?[tab]:[]}})});
            windows[0]={exists:()=>true,miniaturized:()=>false,selectedTab:()=>({tty:()=>front===22?tty:'/dev/ttys931'})};
            function Application(){return {windows,frontmost:()=>active,doScript:(line,options)=>{
              if(options.in!==tab || !deliver(line))throw Error('Fixture shell failed');
              writes++;
              if(active)front=22;
            }};}
            """)
            var now=0.0, reason:String?, reply=""
            func awaitBackground(releaseAt:Double) throws {
                try TerminalProfileLaunchObservation.sendWhenReady(clock:{now},pause:{now += $0},waitingReason:{reason},shellReady:{true}) {
                    if now>=releaseAt {context.evaluateScript("front=31;active=false;")}
                    guard let value=context.evaluateScript(body)?.toString(), context.exception == nil else {
                        throw AppError.message("Background delivery script failed")
                    }
                    let row=try JSONSerialization.jsonObject(with:Data(value.utf8)) as! [String:Any]
                    if row["waiting"] as? Bool == true {
                        try expectEqual(row["commandAttempted"] as? Bool,false)
                        reason=row["error"] as? String
                        return false
                    }
                    reply=value
                    return true
                }
            }
            do { try awaitBackground(releaseAt:.infinity);throw AppError.message("Unexpected delivery") }
            catch {try expect(error.localizedDescription.contains("대상 탭의 키보드 입력이 끝나기"))}
            try expectEqual(context.evaluateScript("writes")?.toInt32(),0)
            now=0
            try awaitBackground(releaseAt:1)
            try expectEqual(context.evaluateScript("writes")?.toInt32(),1)
            try expectEqual(context.evaluateScript("front")?.toInt32(), 31)
            return reply
        }
        let result=try JSONSerialization.jsonObject(with:Data(reply.utf8)) as? [String:String]
        try expectEqual(result?["tty"], target)
        try expect(await waitForFixtureSignal(finished, timeout: .seconds(2)))
        let lines = try String(contentsOf: cwd.appendingPathComponent("delivered"), encoding: .utf8).split(separator: "\n").map(String.init)
        try expectEqual(lines.count, 3)
        try expectEqual(URL(fileURLWithPath: lines[0]).resolvingSymlinksInPath().path, cwd.resolvingSymlinksInPath().path)
        try expectEqual(Array(lines.suffix(2)), ["--resume", entry.conversationID])
    }
}
