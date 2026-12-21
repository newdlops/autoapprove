import Foundation
import JavaScriptCore
import AutoApproveCore

enum ScrollingApprovalFixture {
    static let token = String(repeating: "synthetic_path_", count: 360)
    static let command = "printf " + token + " end"
    static let serverCommand = "/bin/zsh -lc '" + command + "'"
    // The command sent by Codex has three adjacent spans around the awk argument.
    static let quotedServerCommand = #"/bin/zsh -lc '\#(command) | awk '"'{print "'$1}'"'""#
    static let quotedScreen = screen.replacingOccurrences(of: " end", with: " end | awk '{print $1}'")
    static let screen: String = {
        let pieces = stride(from: 0, to: token.count, by: 147).map { String(token.dropFirst($0).prefix(147)) }
        return """
          Would you like to run the following command?

          Environment: local

          Reason: Check the isolated fixture?

          $ printf
          \(pieces.joined(separator: "\n  ")) end

        › 1. Yes, proceed (y)
          2. Yes, and don't ask again for commands that start with `printf
             \(token.prefix(101))
             \(token.dropFirst(101).prefix(101))
        ↓
          Press enter to confirm or esc to cancel
        """
    }()

    // When only three picker rows fit, Codex fills the last row with
    // continuation text and omits both the arrow and the Cancel option.
    static let compactScreen = screen.replacingOccurrences(
        of: "     \(token.dropFirst(101).prefix(101))\n↓\n", with: "")

    // Six heading rows, "$ printf", then 37 wrapped rows of command.
    // Only the first few rows fit above Codex's view-all hint.
    static let clippedScreen: String = {
        let parts = compactScreen.components(separatedBy: "› 1. Yes, proceed (y)")
        let selected = "› 1. Yes, proceed (y)".padding(toLength: 151, withPad: " ", startingAt: 0)
        let lines = parts[0].components(separatedBy: "\n").prefix(18)
        return lines.joined(separator: "\n") + "\n  [… 44 lines] ⌃a view all\n" + selected + parts[1]
    }()

    static func clippedRequest(thread: String, cwd: String, argument: String = command,
                               replacing: JSONObject = [:]) -> JSONObject {
        let argv = ["/bin/zsh", "-lc", argument]
        let decisions: [Any] = ["accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": argv]], "cancel"]
        let fields: JSONObject = ["command": "/bin/zsh -lc '" + argument + "'", "reason": "Check the isolated fixture?",
                                  "proposedExecpolicyAmendment": argv, "availableDecisions": decisions]
        return request(thread: thread, cwd: cwd, replacing: fields.merging(replacing) { _, new in new })
    }

    static func request(thread: String, cwd: String, replacing: JSONObject = [:]) -> JSONObject {
        let decisions: [Any] = ["accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["/bin/zsh", "-lc", command]]], "cancel"]
        var params: JSONObject = ["threadId": thread, "turnId": "turn-1", "itemId": "item-1",
            "kind": "command", "command": serverCommand, "cwd": cwd, "environmentId": "local", "availableDecisions": decisions]
        params.merge(replacing) { _, changed in changed }
        return ["id": "fixture-rpc", "method": "item/commandExecution/requestApproval", "params": params]
    }
}

private func approvalCellWrap(_ text:String,width:Int)->String {
    var result:[String]=[]
    for line in text.components(separatedBy:"\n") {
        var remainder=line
        while remainder.count>width {result.append(String(remainder.prefix(width)));remainder=String(remainder.dropFirst(width))}
        result.append(remainder)
    }
    return result.joined(separator:"\n")
}
private let reflowPermission="Would you like to run the following command?\n\n  $ echo synthetic_한글🙂\n\n› 1. Yes, proceed (y)\n  2. Yes, and don't ask again for commands that start with `echo synthetic-long-command-prefix` (p)\n  3. No, and tell Codex what to do differently (esc)\n\nPress enter to confirm or esc to cancel"

extension ApprovalTests {
    func testScrollingCodexApprovalWithClippedCommand() throws {
        let raw = ScrollingApprovalFixture.clippedScreen
        let original = ScrollingApprovalFixture.command
        let other = original.replacingOccurrences(of: " end", with: " alt")
        let request = ScrollingApprovalFixture.clippedRequest(thread: "root", cwd: "/tmp")
        func verify(_ frame: String, _ requests: [JSONObject]) -> FencedCodexVerification? {
            guard let candidate = PromptDetector.detectServerVerifiedCodex(frame) else { return nil }
            return CodexSubagentApprovals.verifyScrollingCommand(prompt: candidate, home: "/tmp",
                threadID: "root", turnID: "turn-1", activeItems: [], requests: requests, resolved: [])
        }
        try expectNil(PromptDetector.detect(raw, agent: .codex))
        try expectEqual(verify(raw, [request])?.serverCommand, ScrollingApprovalFixture.serverCommand)
        try expectNil(verify(raw, []))
        try expectNil(verify(raw, [request, request]))
        try expectNil(verify(raw, [ScrollingApprovalFixture.request(thread: "root", cwd: "/tmp")]))
        let changes: [JSONObject] = [
            ["command": "/bin/zsh -lc '" + other + "'"],
            ["proposedExecpolicyAmendment": ["/bin/zsh", "-lc", other]],
            ["availableDecisions": ["accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["/bin/zsh", "-lc", other]]], "cancel"] as [Any]],
            ["reason": "A different question?"], ["reason": NSNull()], ["environmentId": "remote"]
        ]
        for change in changes {
            try expectNil(verify(raw, [ScrollingApprovalFixture.clippedRequest(thread: "root", cwd: "/tmp", replacing: change)]))
        }
        for invalid in [
            raw.replacingOccurrences(of: "44 lines", with: "43 lines"),
            raw.replacingOccurrences(of: "⌃a view all", with: "view all"),
            raw.replacingOccurrences(of: "[… 44 lines]", with: "[… 2 lines]\n  [… 44 lines]"),
            raw.replacingOccurrences(of: "$ printf", with: "$ echo"),
            raw.replacingOccurrences(of: "     synthetic_", with: "     different_"),
            raw.replacingOccurrences(of: "Reason: Check", with: "Reason: Skip"),
            raw.replacingOccurrences(of: "› 1.", with: "  1."),
            raw + "\n› draft"
        ] { try expectNil(verify(invalid, [request])) }
    }

    func testScrollingCodexApprovalWithThreePickerRows() throws {
        let raw = ScrollingApprovalFixture.compactScreen
        let continuation = "     " + String(ScrollingApprovalFixture.token.prefix(101))
        let request = ScrollingApprovalFixture.request(thread: "root", cwd: "/tmp")
        func verified(_ frame: String) -> FencedCodexVerification? {
            guard let candidate = PromptDetector.detectServerVerifiedCodex(frame) else { return nil }
            return CodexSubagentApprovals.verifyScrollingCommand(prompt: candidate, home: "/tmp",
                threadID: "root", turnID: "turn-1", activeItems: [], requests: [request], resolved: [])
        }
        try expectFalse(raw.contains("↓"))
        try expectNil(PromptDetector.detect(raw, agent: .codex), "A compact menu cannot authorize an input by itself")
        try expectEqual(verified(raw)?.serverCommand, ScrollingApprovalFixture.serverCommand)
        try expectEqual(PromptDetector.detectServerVerifiedCodex(raw)?.requestIdentity,
                        PromptDetector.detectServerVerifiedCodex(ScrollingApprovalFixture.screen)?.requestIdentity)
        for invalid in [
            raw.replacingOccurrences(of: "\n" + continuation, with: ""),
            raw.replacingOccurrences(of: continuation, with: "  3. Other choice"),
            raw.replacingOccurrences(of: continuation, with: "     different_command"),
            raw.replacingOccurrences(of: continuation, with: "     " + ScrollingApprovalFixture.token + " end"),
            raw.replacingOccurrences(of: " end\n", with: " changed\n"),
            raw.replacingOccurrences(of: "$ printf", with: "$ printf\n  [… 8 lines] ⌃a view all"),
            raw.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2."),
            raw + "\n› draft"
        ] { try expectNil(verified(invalid)) }
    }

    func testScrollingCodexApprovalDecodesOneQuotedArgument() throws {
        guard let prompt = PromptDetector.detectServerVerifiedCodex(ScrollingApprovalFixture.quotedScreen) else {
            throw AppError.message("Missing quoted scroll candidate")
        }
        func verify(_ command: String) -> String? {
            let request = ScrollingApprovalFixture.request(thread: "root", cwd: "/tmp", replacing: ["command": command])
            return CodexSubagentApprovals.verifyScrollingCommand(prompt: prompt, home: "/tmp", threadID: "root",
                turnID: "turn-1", activeItems: [], requests: [request], resolved: [])?.serverCommand
        }
        let mixed = ScrollingApprovalFixture.quotedServerCommand
        let escaped = #"/bin/bash -lc '\#(ScrollingApprovalFixture.command) | awk '\''{print $1}'\'''"#
        try expectEqual(verify(mixed), mixed)
        try expectEqual(verify(escaped), escaped)
        for bad in [String(mixed.dropLast()), mixed + " extra", mixed + "; echo other",
                    mixed + " > output", mixed + "'unfinished", mixed.replacingOccurrences(of: "$1", with: "$2")] {
            try expectNil(verify(bad), "Only a complete single shell argument matching the entire screen is valid")
        }
    }

    func testScrollingCodexApprovalRequiresLiveMatchingCommand() throws {
        let raw = ScrollingApprovalFixture.screen
        let cwd = "/tmp/scrolling-codex"
        let thread = "00000000-0000-4000-8000-000000000010"
        try expectNil(PromptDetector.detect(raw, agent: .codex), "A missing cancel option never suffices on its own")
        try expectNil(PromptDetector.detect(raw, agent: .claude))
        guard let prompt = PromptDetector.detectServerVerifiedCodex(raw) else { throw AppError.message("Missing scrolling menu") }
        try expectEqual(prompt.answer, "1")
        let request = ScrollingApprovalFixture.request(thread: thread, cwd: cwd)
        func verify(_ requests: [JSONObject], _ active: [JSONObject] = [], resolved: Set<String> = []) -> FencedCodexVerification? {
            CodexSubagentApprovals.verifyScrollingCommand(prompt: prompt, home: cwd, threadID: thread,
                turnID: "turn-1", activeItems: active, requests: requests, resolved: resolved)
        }
        let command = ScrollingApprovalFixture.serverCommand
        let item: JSONObject = ["id": "item-1", "status": "inProgress", "type": "commandExecution", "command": command, "cwd": cwd]
        try expectEqual(verify([request])?.serverCommand, command, "Keep the full command even when history omits the item")
        try expectEqual(verify([request], [item])?.serverCommandCWD, cwd)
        try expectNil(verify([]))
        try expectNil(verify([request, request]))
        try expectNil(verify([request], resolved: ["s:fixture-rpc"]))
        try expectNil(verify([request], [item, item]))
        try expectNil(verify([request], [item.merging(["processId": "123"]) { _, new in new }]))
        try expectNil(verify([request], [item.merging(["id": "other"]) { _, new in new }]))
        try expectNil(verify([request.merging(["method": "item/fileChange/requestApproval"]) { _, new in new }]))
        let changes: [JSONObject] = [
            ["threadId": "other"], ["turnId": "other"], ["itemId": ""], ["kind": "writeStdin"],
            ["kind": "humanCommand"], ["environmentId": "remote"], ["cwd": "relative"],
            ["command": command.replacingOccurrences(of: " end", with: " extra end")],
            ["command": command.replacingOccurrences(of: " end", with: "\nend")],
            ["command": command.replacingOccurrences(of: " end", with: "  end")],
            ["availableDecisions": ["acceptForSession", "cancel"]], ["networkApprovalContext": ["host": "example.invalid"]],
            ["additionalPermissions": ["network": true]]
        ]
        for change in changes {
            try expectNil(verify([ScrollingApprovalFixture.request(thread: thread, cwd: cwd, replacing: change)]))
        }
    }

    func testScrollingCodexApprovalChecksVisibleMenuAndFinalFrame() throws {
        let raw = ScrollingApprovalFixture.screen
        for invalid in [
            raw.replacingOccurrences(of: "↓", with: ""),
            raw.replacingOccurrences(of: "↓", with: "↑"),
            raw.replacingOccurrences(of: "↓", with: "  3. Select model\n↓"),
            raw.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2."),
            raw.replacingOccurrences(of: "Yes, proceed (y)", with: "Yes, always (y)"),
            raw.replacingOccurrences(of: "don't ask again", with: "save the session"),
            raw.replacingOccurrences(of: "Environment: local", with: "Environment: unknown"),
            raw.replacingOccurrences(of: "$ printf", with: "$ printf\n  [… 4 lines]"),
            raw.replacingOccurrences(of: "or esc to cancel", with: "or esc to…"),
            "```text\n" + raw, raw + "\n› unfinished draft"
        ] { try expectNil(PromptDetector.detectServerVerifiedCodex(invalid)) }
        let changed = raw.replacingOccurrences(of: "`printf", with: "`echo")
        guard let mismatch = PromptDetector.detectServerVerifiedCodex(changed) else { throw AppError.message("Missing scope candidate") }
        let request = ScrollingApprovalFixture.request(thread: "thread", cwd: "/tmp")
        try expectNil(CodexSubagentApprovals.verifyScrollingCommand(prompt: mismatch, home: "/tmp", threadID: "thread",
            turnID: "turn-1", activeItems: [], requests: [request], resolved: []))
        let lease = FencedCodexApprovalLease(expiresAt: Date().addingTimeInterval(5))
        let script = try TerminalAdapter.approvalScript(tty: "/dev/scroll", expectedScreen: raw, agent: .codex,
            permit: nil, fencedLease: lease)
        let js = JSContext()!
        js.evaluateScript("""
        var writes=[],tab={tty:()=>'/dev/scroll',contents:()=>current,processes:()=>['codex']};
        function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[tab]}],doScript:value=>writes.push(value)};}
        """)
        for frame in [changed, raw.replacingOccurrences(of: "$ printf", with: "$ echo"), raw + "\n› draft"] {
            js.setObject(frame, forKeyedSubscript: "current" as NSString)
            try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "screenChanged")
        }
        js.setObject(raw, forKeyedSubscript: "current" as NSString)
        try expectEqual(js.evaluateTerminalFixture(script)?.toString(), "sent")
        try expectEqual(js.evaluateScript("JSON.stringify(writes)")?.toString(), "[\"\"]", "Only confirm the selected first choice")
    }

    func testCodexApprovalCellWrappedChoicesAndSubagentPreserveOneTimeScope() throws {
        for child in [false,true] {
            let raw=child ? reflowPermission.replacingOccurrences(of:"\n\n  $",with:"\n\nThread: synthetic [explorer]\n\n  $")+" or o to open thread":reflowPermission
            let original=PromptDetector.detect(raw,agent:.codex)!
            for width in 20...120 {
                let wrapped=approvalCellWrap(raw,width:width)
                let detected=PromptDetector.detect(wrapped,agent:.codex)
                try expectEqual(detected?.answer,"1","Every complete cell-wrapped permission must remain recognizable at width \(width)")
                try expectEqual(detected?.requestIdentity,original.requestIdentity,"Reflow must not turn the same request into another permission")
                try expectEqual(detected?.dialog,wrapped,"Keep the complete original command and dialog for final validation")
                let units=Array(wrapped.utf16)
                let cocoa=units.withUnsafeBufferPointer {NSString(characters:$0.baseAddress!,length:$0.count) as String}
                try expectEqual(PromptDetector.detect(cocoa,agent:.codex)?.requestIdentity,original.requestIdentity,"Cocoa and native screen paths must agree")
            }
            let ansi="\u{1b}[33m"+raw.replacingOccurrences(of:"\n",with:"\r\n")+"\u{1b}[0m"
            for width in [20,24,25,40,60,80,120] {
                let cells=try OriginalTerminalScreen.render(ansi:ansi,columns:width,rows:80,tty:"/dev/reflow")
                try expectEqual(PromptDetector.detect(cells.contents,agent:.codex)?.requestIdentity,original.requestIdentity)
                let clipped=try OriginalTerminalScreen.render(ansi:ansi,columns:width,rows:4,tty:"/dev/reflow")
                try expectNil(PromptDetector.detect(clipped.contents,agent:.codex))
            }
        }
    }
    func testCodexAllowReasonCannotReplaceTheEnclosingCommandHeading() throws {
        let reason="Reason: Inspect the synthetic workspace.\nAllow the sandboxed process to inspect the fixture."
        let raw=reflowPermission.replacingOccurrences(of:"\n\n  $",with:"\n\n"+reason+"\n\n  $")
        for width in [25,40,60,80,120] {
            let detected=PromptDetector.detect(approvalCellWrap(raw,width:width),agent:.codex)
            try expectEqual(detected?.answer,"1","A reason paragraph is not another tool capability prompt")
            try expect(detected?.summary.contains("Would") == true)
        }
        let later=raw+"\n\nAllow Preview?\n\n  $ echo new-tool-request\n\n› 1. Allow once\n  2. Always allow\n  3. Cancel\n\nEnter to confirm or esc to cancel"
        let current=PromptDetector.detect(later,agent:.codex)
        try expectEqual(current?.answer,"1","A genuine later Allow card must replace the old command, even when its body contains a command")
        try expect(current?.summary.hasPrefix("Allow Preview?")==true,"Keep the current tool request's own identity")
    }
    func testCodexReflowNeverCompletesClippedUnknownOrTaskChoices() throws {
        for raw in [
            reflowPermission.replacingOccurrences(of:"Yes, proceed (y)",with:"Yes, use staging (y)"),
            reflowPermission.replacingOccurrences(of:"No, and tell Codex what to do differently (esc)",with:"No, use production (esc)"),
            reflowPermission.replacingOccurrences(of:"Yes, proceed (y)",with:"Yes, pro…"),
            reflowPermission.replacingOccurrences(of:"Press enter to confirm or esc to cancel",with:"Press enter to conf…"),
            reflowPermission.replacingOccurrences(of:"› 1.",with:"  1.").replacingOccurrences(of:"  3.",with:"› 3."),
            reflowPermission+"\nWhich project should we change?\n› 1. Staging\n  2. Production\nEnter to confirm or esc to cancel"
        ] {
            for width in [25,40,60,80,120] {try expectNil(PromptDetector.detect(approvalCellWrap(raw,width:width),agent:.codex))}
        }
    }
    func testCodexReflowFinalValidatorStillChecksExactCommandAndQuestion() throws {
        let wrapped=approvalCellWrap(reflowPermission,width:40)
        let context=JSContext()!
        context.setObject(wrapped,forKeyedSubscript:"current" as NSString)
        context.evaluateScript("var writes=[];var tab={tty:()=>'/dev/reflow',contents:()=>current,processes:()=>['codex']};function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[tab]}],doScript:value=>writes.push(value)};}")
        let script=try TerminalAdapter.approvalScript(tty:"/dev/reflow",expectedScreen:wrapped,agent:.codex)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"sent")
        try expectEqual(context.evaluateScript("writes.join(',')")?.toString(),"")
        for changed in [wrapped.replacingOccurrences(of:"synthetic_",with:"different_"),"Which environment?\n› 1. Staging\n  2. Production\nEnter to confirm or esc to cancel"] {
            context.setObject(changed,forKeyedSubscript:"current" as NSString)
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"screenChanged")
        }
        try expectEqual(context.evaluateScript("writes.length")?.toInt32(),1,"A valid wrapped frame never authorizes a different command or an intervening question")
    }
}
