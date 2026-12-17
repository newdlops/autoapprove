#if DEBUG
import Foundation
import JavaScriptCore
import TerminalInputSupport
@testable import AutoApproveCore

extension ApprovalTests {
    func testGroupInterruptInput() throws {
        let header = "• Working (1s • esc to interrupt)"
        let prompt = "› Ask Codex to do anything"
        let footer = "gpt-5.4 default · ~\n← for agents               ⚠ 1 · f2"
        let working = "\(header)\n\(prompt)\n\(footer)"
        let identity = TTYInputIdentity(pid: 12345, processGroup: 12345, uid: getuid(), effectiveUID: geteuid(),
            device: 42, startSeconds: 1700000000, startMicroseconds: 123)
        let target = ScreenTarget(tty: "/dev/fixture", jobPIDs: [identity.pid], sourcePID: identity.pid,
                                  sourceStarted: identity.processStart, sourceIdentity: identity)
        let delivered = try TerminalDeviceInput.deliverMemberInterrupt(target: target, screen: working, agent: .codex,
            input: .init(kind: .escape), captureIdentity: { _ in identity }, run: { script in
                let js = JSContext()!
                js.setObject(working, forKeyedSubscript: "expected" as NSString)
                js.evaluateScript("""
                let raw = expected, active = '/dev/other', duplicate = false, writes = [];
                const ObjC = {import:()=>{}}, $ = {CGEventSourceSecondsSinceLastEventType:()=>0,CGEventSourceFlagsState:()=>0};
                const tab = {tty:()=>'/dev/fixture', processes:()=>['codex'], contents:()=>raw};
                const windows = () => [{frontmost:()=>true,miniaturized:()=>false,tabs:()=>[tab],selectedTab:()=>({tty:()=>active})}];
                windows.id = () => [71];
                windows.tabs = {tty:()=>[duplicate?[tab.tty(),tab.tty()]:[tab.tty()]]};
                windows.byId = id=>({tabs:{whose:query=>()=>id===71 && query.tty===tab.tty()?[tab]:[]}});
                function Application(){return {windows, running:()=>true, frontmost:()=>true,
                  doScript:(text, options)=>{ if (options.in !== tab) throw Error('Wrong tab'); writes.push(text); }};}
                raw = raw.replace('• Working (1s','◦ Working (2s');
                """)
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
                try expectEqual(js.evaluateScript("writes[0]")?.toString(), "\u{1b}[27u")
                js.evaluateScript("active=tab.tty()")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "focusHeld")
                js.evaluateScript("active='/dev/other'; duplicate=true")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "missingTarget")
                js.evaluateScript("duplicate=false; raw=expected.replace('Ask Codex to do anything','my draft')")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "screenChanged")
                js.evaluateScript("raw=expected.replace('esc to interrupt','esc to close')")
                try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "screenChanged")
                try expectEqual(js.evaluateScript("writes.length")?.toInt32(), 1)
                try expectNil(js.exception)
                return "sent"
            })
        try expectEqual(delivered, .sent)
        // A real draft containing the placeholder differs only in the footer.
        for raw in ["\(prompt)\n\(footer)", "\(header)\n› save my draft\n\(footer)",
                    "\(header)\n\(prompt)\n\(footer)\ntab to queue message",
                    "\(header)\n\(prompt)\ngpt-5.4 default · ~\ntab to que\nue message",
                    "\(header)\n› \ntext on another line\n\(footer)",
                    "\(header)\n• Queued follow-up inputs\n↳ later\n⇧← edit last queued message\n\(prompt)\n\(footer)",
                    working.replacingOccurrences(of: "esc to interrupt", with: "ctrl+c to interrupt"),
                    working.replacingOccurrences(of: "esc to interrupt", with: "esc to cancel")] {
            let denied = try TerminalDeviceInput.deliverMemberInterrupt(target: target, screen: raw, agent: .codex,
                input: .init(kind: .escape), captureIdentity: { _ in identity },
                run: { _ in throw AppError.message("An unsafe composer reached the writer") })
            try expectEqual(denied, .screenChanged)
        }
        let agy = "esc to cancel\n────────\n> \n────────\nModel | main"
        try expect(GroupMemberInterrupt.ready(agy, agent: .agy))
        try expectFalse(GroupMemberInterrupt.ready(agy.replacingOccurrences(of: "> ", with: "> draft"), agent: .agy))
        try expectFalse(GroupMemberInterrupt.ready(working, agent: .shell))
    }
}
#endif
