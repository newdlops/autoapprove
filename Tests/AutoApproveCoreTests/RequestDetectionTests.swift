import Foundation
import JavaScriptCore
import AutoApproveCore

private let permissionFixture = "Would you like to run the following command?\n\n  $ echo 한글\n\n› 1. Yes, proceed (y)\n  2. No, and tell Codex what to do differently (esc)\n\nEnter to confirm or esc to cancel"
private let claudePermissionFixture = "Bash command\n  echo 한글\nDo you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel"
private let questionFixture = "어떤 환경을 사용할까요?\n❯ 1. 개발 환경\n  2. 테스트 환경\nEnter to select · Esc to cancel"
// Sanitized shape of the observed two-choice MCP permission (no remembered scopes).
let codexMCPToolPermissionFixture = #"""
  Allow the fixture MCP server to run tool "fixture_tool"?

  Arguments: {"text":"\u{4}"}

  › 1. Allow   Run the tool and continue
    2. Cancel  Cancel this tool call

  enter to submit | esc to cancel
"""#
let codexTerminalInputPermissionFixture = #"""
Would you like to send input to terminal 75522?

Environment: local

Reason: Send input to an existing terminal. This terminal was launched outside the sandbox, bypassing any managed network proxy. The cwd is its launch directory; the terminal’s
current directory and state may have changed.

Input: “\u{4}”

› 1. Yes, proceed (y)
2. No, and tell Codex what to do differently (esc)

Press enter to confirm or esc to cancel
"""#
private let reportedCodexPermissionFixture = """
Would you like to run the following command?

Environment: local

$ rg -n 'lora|adapter|error|warn' .cache/product-evaluation/server-clean.log

› 1. Yes, proceed (y)
  2. Yes, and don't ask again for commands that start with `rg -n 'lora|adapter|error|warn' .cache/product-evaluation/server-clean.log` (p)
  3. No, and tell Codex what to do differently (esc)

Press enter to confirm or esc to cancel
"""
/// A long "don't ask again" command wraps at the label column; its text may begin with `>`.
private let wrappedRedirectFixture = """
Would you like to run the following command?

  $ /usr/bin/time -p /bin/ps -axo pid=,tty= > /private/tmp/process-timing.txt

› 1. Yes, proceed (y)
  2. Yes, and don't ask again for commands that
     start with `/usr/bin/time -p /bin/ps -axo pid=,tty=
     > /private/tmp/process-timing.txt` (p)
  3. No, and tell Codex what to do differently
     (esc)

  Press enter to confirm or esc to cancel
"""
/// Claude Code 2.1.281 screens rendered at 56 and 70 columns from an isolated PTY.
private let claudeBashPermissionFixture = """
────────────────────────────────────────────────────────
 Bash command
 Tip: auto mode handles these prompts for you — choose
 "switch to auto mode" below

   │ ./scripts/some-really-long-deployment-helper-scr
   │ ipt-name.sh --target staging --verbose
   Run the fixture command

 This command requires approval

 Do you want to proceed?
 ❯ 1. Yes
   2. Yes, and don’t ask again for: ./scripts/some-reall
      y-long-deployment-helper-script-name.sh *
   3. Yes, and switch to auto mode · auto mode handles
      these prompts for you
   4. No

 Esc to cancel · Tab to amend
"""
private let claudeCreatePermissionFixture = """
 Create file
 notes/fixture-output.md
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
  1 hello
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
 Do you want to create fixture-output.md?
 ❯ 1. Yes
   2. Yes, and switch to accept edits (auto-approve file edits and
      common file commands) for this session (shift+tab)
   3. No

 Esc to cancel · Tab to amend
"""

extension ApprovalTests {
    func testCodexToolPermissionOneTimeAllowVariants() throws {
        let original = codexMCPToolPermissionFixture
        for heading in ["Allow the fixture MCP server to run tool \"fixture_tool\"?", "Approve app tool call?"] {
            for label in ["Allow once", "Allow this time", "Allow this request only"] {
                for description in ["", "   Run the tool and continue"] {
                    let frame = original.replacingOccurrences(of:"Allow the fixture MCP server to run tool \"fixture_tool\"?",with:heading)
                        .replacingOccurrences(of:"Allow   Run the tool and continue",with:label+description)
                    let prompt = PromptDetector.detect(frame,agent:.codex)
                    try expectEqual(prompt?.answer,"1","A tool's explicit one-time permission must stay a one-time choice")
                    try expectEqual(prompt?.dialog,frame)
                    for iterm in [false,true] {
                        let context = JSContext()!; context.setObject(frame,forKeyedSubscript:"current" as NSString)
                        context.evaluateScript("""
                        var writes=[];
                        const session={tty:()=>'/dev/fixture',contents:()=>current,processes:()=>['codex'],variable:()=>42,rows:()=>100,write:v=>writes.push(v.text)};
                        const tab={...session,sessions:()=>[session]};
                        function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[tab]}],doScript:v=>writes.push(v)};}
                        """)
                        let target = ScreenTarget(tty:"/dev/fixture",jobPIDs:[42])
                        let script = iterm ? try ITermAdapter.approvalScript(target:target,expectedScreen:frame,agent:.codex)
                            : try TerminalAdapter.approvalScript(tty:target.tty,expectedScreen:frame,agent:.codex)
                        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"sent")
                        try expectEqual(context.evaluateScript("JSON.stringify(writes)")?.toString(), "[\"\"]")
                        context.setObject(frame.replacingOccurrences(of:#"\u{4}"#,with:"changed argument"),forKeyedSubscript:"current" as NSString)
                        try expectEqual(context.evaluateTerminalFixture(script)?.toString(),"screenChanged")
                        try expectEqual(context.evaluateScript("writes.length")?.toInt32(),1)
                        try expectNil(context.exception)
                    }
                }
            }
        }
        for label in ["Always allow", "Allow another tool", "Allow once and deploy", "Allow once Run another tool instead"] {
            try expectNil(PromptDetector.detect(original.replacingOccurrences(of:"Allow   Run the tool and continue",with:label),agent:.codex))
        }
        let ambiguous = original.replacingOccurrences(of:"    2. Cancel",with:"    2. Allow once\n    3. Cancel")
        try expectNil(PromptDetector.detect(ambiguous,agent:.codex))
        let cancel = original.replacingOccurrences(of:"Allow   Run the tool and continue",with:"Allow once")
            .replacingOccurrences(of:"› 1.",with:"  1.").replacingOccurrences(of:"    2.",with:"  › 2.")
        try expectNil(PromptDetector.detect(cancel,agent:.codex))
    }

    func testCodexToolPermissionHeadingWhitespace() throws {
        let original = codexMCPToolPermissionFixture
        for separator in ["\t","\u{00a0}","\u{202f}","\u{2003}"] {
            let frame = original.replacingOccurrences(of:"Allow the fixture",with:"Allow"+separator+"the fixture")
            try expectEqual(PromptDetector.detect(frame,agent:.codex)?.answer,"1","The Allow word boundary is Unicode whitespace")
            let cocoa = NSString(string:frame).copy() as! NSString
            try expectEqual(PromptDetector.detect(cocoa as String,agent:.codex)?.answer,"1")
        }
        for prefix in ["Allowing", "Allowance", "Allow_another", "Allowlisted"] {
            try expectNil(PromptDetector.detect(original.replacingOccurrences(of:"Allow the fixture",with:prefix+" the fixture"),agent:.codex))
        }
        try expectNil(PromptDetector.detect("```\n"+original+"\n```",agent:.codex))
    }

    func testCodexMCPToolPermissionWithTwoChoices() throws {
        let original = codexMCPToolPermissionFixture
        let variants = [original,
            original.replacingOccurrences(of: "Allow the fixture MCP server to run tool", with: "Allow the fixture MCP server\n  to run tool"),
            original.replacingOccurrences(of: "Run the tool and continue", with: "Run the tool and\n               continue."),
            original.replacingOccurrences(of: "   Run the tool and continue", with: "")
                .replacingOccurrences(of: "  Cancel this tool call", with: ""),
            original.replacingOccurrences(of: "enter to submit | esc to cancel", with: "Enter to submit\n  | Esc to cancel"),
            original.replacingOccurrences(of: "Allow the fixture MCP server to run tool \"fixture_tool\"?", with: "Approve app tool call?"),
            original.replacingOccurrences(of: "\n", with: "\r\n")]
        for frame in variants {
            let prompt = PromptDetector.detect(frame, agent: .codex)
            try expectEqual(prompt?.answer, "1", "A complete Allow/Cancel tool permission must be recognized")
            try expectEqual(prompt?.dialog, frame.replacingOccurrences(of: "\r\n", with: "\n"), "Keep exact request bytes for final validation")
        }
        try expectEqual(QuestionDetector.detect(original, agent: .codex)?.phase, .approval)
        for columns in [24, 40, 80, 160] {
            let grid = try OriginalTerminalScreen.render(ansi: "\u{1B}[36m" + original.replacingOccurrences(of: "\n", with: "\r\n") + "\u{1B}[0m", columns: columns, rows: 40, tty: "/dev/fixture")
            try expectEqual(PromptDetector.detect(grid.contents, agent: .codex)?.answer, "1", "Colored \(columns)-column terminal cells")
        }
        let cancelled = original.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2.")
        for invalid in [cancelled,
            original.replacingOccurrences(of: "enter to submit | esc to cancel", with: ""),
            original.replacingOccurrences(of: "Run the tool and continue", with: "Run another tool instead"),
            original.replacingOccurrences(of: "Allow   Run", with: "Always allow   Run"),
            original.replacingOccurrences(of: "Allow   Run", with: #"\u0041llow   Run"#),
            original.replacingOccurrences(of: "Allow the fixture", with: "Allowing the fixture"),
            original.replacingOccurrences(of: "    2.", with: "  › 2."),
            original.replacingOccurrences(of: "\n  enter", with: "\n    3. Choose another tool\n  enter"),
            original + "\n› Another message", "```\n" + original + "\n```"] {
            try expectNil(PromptDetector.detect(invalid, agent: .codex))
        }
        try expectEqual(QuestionDetector.detect(cancelled, agent: .codex)?.phase, .approval)
    }

    func testCodexMCPToolPermissionEscapesAndExactDelivery() throws {
        for payload in [#"\u{4}"#, #"\u0004"#, #"\x04"#, #"\u0041llow"#, #"\u001b[31mYes\u001b[0m"#, #"\n\t\\\""#] {
            let original = codexMCPToolPermissionFixture.replacingOccurrences(of: #"\u{4}"#, with: payload)
                .replacingOccurrences(of: "fixture_tool", with: #"fixture\"tool\\name"#)
            // A JSON escape for the selection arrow is decoded once at the transport boundary.
            let encoded = String(decoding: try JSONSerialization.data(withJSONObject: ["screen": original]), as: UTF8.self)
                .replacingOccurrences(of: "›", with: #"\u203a"#)
            let decoded = try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as! JSONObject
            let screen = decoded["screen"] as! String
            try expect(screen.utf8.elementsEqual(original.utf8), "JSON decoding must not recursively interpret printed escapes")
            let prompt = PromptDetector.detect(screen, agent: .codex)
            try expectEqual(prompt?.answer, "1")
            try expectEqual(prompt?.dialog, original)
            for iterm in [false, true] {
                let context = JSContext()!
                context.setObject(screen, forKeyedSubscript: "current" as NSString)
                context.evaluateScript("""
                var writes = [];
                const session = {tty: () => '/dev/fixture', contents: () => current, processes: () => ['codex'],
                  variable: () => 42, rows: () => 100, write: value => writes.push(value.text)};
                const tab = {...session, sessions: () => [session]};
                function Application() { return {frontmost:()=>false,running: () => true, windows: () => [{tabs: () => [tab]}], doScript: value => writes.push(value)}; }
                """)
                let script = iterm
                    ? try ITermAdapter.approvalScript(target: ScreenTarget(tty: "/dev/fixture", jobPIDs: [42]), expectedScreen: screen, agent: .codex)
                    : try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: screen, agent: .codex)
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent", "Escaped tool names and arguments survive final validation")
                try expectNil(context.exception)
                try expectEqual(context.evaluateScript("writes.join(',')")?.toString(), "", "Submit the selected one-time option")
                context.setObject(screen.replacingOccurrences(of: payload, with: "\u{4}"), forKeyedSubscript: "current" as NSString)
                try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "screenChanged", "Literal escape text must differ from a real control byte")
                try expectEqual(context.evaluateScript("writes.length")?.toInt32(), 1)
            }
            try expect(PromptDetector.detect(screen.replacingOccurrences(of: payload, with: "other argument"), agent: .codex)?.requestIdentity != prompt?.requestIdentity)
        }
    }

    func testCodexTerminalInputEscapesSurviveScreenAndDelivery() throws {
        for payload in [#"\u{4}"#, #"\u0004"#, #"\x04"#, #"\u{1b}[31m"#, #"\n\t"#] {
            let original = codexTerminalInputPermissionFixture.replacingOccurrences(of: #"\u{4}"#, with: payload)
            let context = JSContext()!
            context.setObject(original, forKeyedSubscript: "current" as NSString)
            context.evaluateScript("""
            var writes = [];
            const tab = {tty: () => '/dev/fixture', contents: () => current, processes: () => ['codex']};
            function Application() { return {frontmost:()=>false,running: () => true, windows: () => [{tabs: () => [tab]}], doScript: value => writes.push(value)}; }
            """)
            let encoded = context.evaluateScript(try TerminalAdapter.screenScript(ttys: ["/dev/fixture"]))!.toString()!
            try expectNil(context.exception)
            let screen = try JSONDecoder().decode(TerminalSnapshot.self, from: Data(encoded.utf8)).screens[0].contents
            try expect(screen.utf8.elementsEqual(original.utf8), "Screen JSON must preserve each literal escape byte")
            let prompt = PromptDetector.detect(screen, agent: .codex)!
            try expect(prompt.summary.contains("Input: “" + payload + "”"))
            try expectEqual(prompt.dialog, original)
            let script = try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: screen, agent: .codex)
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent", "Swift JSON and JXA must not decode literal escapes")
            try expectNil(context.exception)
            try expectEqual(context.evaluateScript("writes.join(',')")?.toString(), "", "Only Return submits the selected approval choice")
            context.setObject(original.replacingOccurrences(of: payload, with: "\u{4}"), forKeyedSubscript: "current" as NSString)
            try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "screenChanged", "A control character is different from its printed escape")
            try expectEqual(context.evaluateScript("writes.length")?.toInt32(), 1)
            for columns in [80, 240] {
                let grid = try OriginalTerminalScreen.render(ansi: "\u{1B}[33m" + original.replacingOccurrences(of: "\n", with: "\r\n") + "\u{1B}[0m", columns: columns, rows: 60, tty: "/dev/fixture")
                try expect(grid.contents.contains("Input: “" + payload + "”"), "ANSI cell rendering must keep printed escapes")
                try expectEqual(PromptDetector.detect(grid.contents, agent: .codex)?.answer, "1")
            }
        }
    }

    func testCodexTerminalInputPermissionAndWrapping() throws {
        let original = codexTerminalInputPermissionFixture
        let identity = PromptDetector.detect(original, agent: .codex)?.requestIdentity
        try expectNotNil(identity, "The reported terminal input permission must be recognized")
        let heading = "Would you like to send input to terminal 75522?"
        let variants = [original, "Earlier output\n" + original,
            original.replacingOccurrences(of: heading, with: "Would you like to send input\nto terminal 75522?"),
            original.replacingOccurrences(of: heading, with: "Would you like to send input to term\ninal 75522?"),
            original.replacingOccurrences(of: heading, with: "Would you like to send input to terminal\n755\n22?"),
            original.replacingOccurrences(of: heading, with: "Would you like to send input to terminal 75522\n?"),
            original.replacingOccurrences(of: "Yes, proceed (y)", with: "Yes, proceed\n     (y)")
                .replacingOccurrences(of: "what to do differently (esc)", with: "what to do\n   differently (esc)")
                .replacingOccurrences(of: "Press enter to confirm or esc to cancel", with: "Press enter to\nconfirm or esc to cancel")]
        for frame in variants {
            let prompt = PromptDetector.detect(frame, agent: .codex)
            try expectEqual(prompt?.answer, "1", frame)
            try expectEqual(prompt?.requestIdentity, identity, "Wrapping and earlier output must not replay the request")
            try expectEqual(prompt?.dialog, frame.hasPrefix("Earlier output") ? original : frame, "Delivery retains the exact dialog")
            try expectEqual(PromptDetector.detect(frame.replacingOccurrences(of: "\n", with: "\r\n"), agent: .codex)?.dialog, prompt?.dialog)
        }
        try expectNil(PromptDetector.detect(original, agent: .shell))
        try expectNil(PromptDetector.detect(original, agent: .claude))
    }

    func testCodexTerminalInputPermissionBoundsAndIdentity() throws {
        let original = codexTerminalInputPermissionFixture
        let heading = "Would you like to send input to terminal 75522?"
        for invalid in ["Would you like to send input to terminal ?", "Would you like to send input to terminal 75522",
                        "Would you like to send input to terminal …?", "Would you like to send input to terminal abc?",
                        "Would you like to send input to terminal 75522? then deploy?",
                        "Would you like to send input to terminal\n\n75522?"] {
            try expectNil(PromptDetector.detect(original.replacingOccurrences(of: heading, with: invalid), agent: .codex))
        }
        let selectedNo = original.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "\n2. No", with: "\n› 2. No")
        try expectNil(PromptDetector.detect(selectedNo, agent: .codex))
        try expectEqual(QuestionDetector.detect(selectedNo, agent: .codex)?.phase, .approval)
        try expectNil(PromptDetector.detect(original.replacingOccurrences(of: "Press enter to confirm or esc to cancel", with: ""), agent: .codex))
        for history in [original + "\nWorking…", original + "\n› Another input", "```\n" + original + "\n```", original.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")] {
            try expectNil(PromptDetector.detect(history, agent: .codex))
        }
        let identity = PromptDetector.detect(original, agent: .codex)!.requestIdentity
        for changed in [original.replacingOccurrences(of: "75522?", with: "75523?"),
                        original.replacingOccurrences(of: #"\u{4}"#, with: #"\u{3}"#),
                        original.replacingOccurrences(of: "Environment: local", with: "Environment: remote"),
                        original.replacingOccurrences(of: "may have changed", with: "has changed")] {
            try expect(PromptDetector.detect(changed, agent: .codex)?.requestIdentity != identity, "Terminal, payload, environment and reason identify the request")
        }
    }

    func testWrappedLabelTextMayLookLikeACursorOrAnOption() throws {
        let wrappedCommand = "start with `/usr/bin/time -p /bin/ps -axo pid=,tty=\n     > /private/tmp/process-timing.txt` (p)"
        let arrow = wrappedRedirectFixture.replacingOccurrences(of: wrappedCommand, with: "start with `node -e 'live.filter(x=\n     >x.automatic)'` (p)")
        let numbered = wrappedRedirectFixture.replacingOccurrences(of: wrappedCommand, with: "start with `printf 'step 1. ok\n     2. done'` (p)")
        for screen in [wrappedRedirectFixture, arrow, numbered] {
            let prompt = PromptDetector.detect(screen, agent: .codex)
            try expectEqual(prompt?.answer, "1", screen)
            try expectEqual(prompt?.dialog, screen, "Delivery still validates the original wrapping")
        }
        // At the option column, a cursor is another input rather than wrapped label text.
        try expectNil(PromptDetector.detect(wrappedRedirectFixture.replacingOccurrences(of: "  3. No", with: "› Explain this codebase\n  3. No"), agent: .codex))
        try expectNil(PromptDetector.detect(wrappedRedirectFixture.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  3. No", with: "› 3. No"), agent: .codex))
        try expectNil(PromptDetector.detect(numbered.replacingOccurrences(of: "\n     2. done", with: "\n  2. done"), agent: .codex))
    }

    func testClaudeCode2128PermissionMenus() throws {
        let prefixOnly = claudePermissionFixture.replacingOccurrences(of: "  2. No\nEsc to cancel", with: "  2. Yes, and don’t ask again for: node *\n  3. No\n\nEsc to cancel · Tab to amend")
        let directory = claudeBashPermissionFixture.replacingOccurrences(of: "Yes, and don’t ask again for: ./scripts/some-reall\n      y-long-deployment-helper-script-name.sh *", with: "Yes, and always allow access to /private/tmp from this project")
        for screen in [claudeBashPermissionFixture, claudeCreatePermissionFixture, prefixOnly, directory] {
            let prompt = PromptDetector.detect(screen, agent: .claude)
            try expectEqual(prompt?.answer, "1", screen)
            try expectEqual(prompt?.dialog, screen, "Claude validates the complete screen")
            let selectedNo = screen.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  2. Yes", with: "❯ 2. Yes")
            try expectNil(PromptDetector.detect(selectedNo, agent: .claude))
            try expectEqual(QuestionDetector.detect(selectedNo, agent: .claude)?.phase, .approval, "A manual Claude request is reported, not unknown")
            try expectNil(PromptDetector.detect(screen + "\n work | main | Opus 4.7 | ctx 3%", agent: .claude))
        }
        let differentTask = claudeBashPermissionFixture.replacingOccurrences(of: "Yes, and switch to auto mode · auto mode handles\n      these prompts for you", with: "Yes, and switch to the production branch for this session")
        try expectNil(PromptDetector.detect(differentTask, agent: .claude))
        try expectEqual(QuestionDetector.detect(differentTask, agent: .claude)?.phase, .approval)
    }

    func testCodexRequestIdentitySeparatesCommandsFromRendering() throws {
        let original = PromptDetector.detect(reportedCodexPermissionFixture, agent: .codex)!
        for rendering in ["Earlier output\n" + reportedCodexPermissionFixture,
                          reportedCodexPermissionFixture.replacingOccurrences(of: "product-evaluation", with: "product-\n    evaluation"),
                          reportedCodexPermissionFixture.replacingOccurrences(of: " (p)", with: " (a)"),
                          reportedCodexPermissionFixture.replacingOccurrences(of: "$ rg -n", with: "$  rg  -n")] {
            let prompt = PromptDetector.detect(rendering, agent: .codex)!
            try expectEqual(prompt.requestIdentity, original.requestIdentity, "Rendering and choice shortcuts do not create another permission")
            try expectEqual(prompt.dialog, rendering.hasPrefix("Earlier output") ? reportedCodexPermissionFixture : rendering,
                "Final delivery must still check original whitespace, choices and complete command")
        }
        for changed in [reportedCodexPermissionFixture.replacingOccurrences(of: "server-clean.log", with: "other.log"),
                        reportedCodexPermissionFixture.replacingOccurrences(of: "Environment: local", with: "Environment: remote")] {
            try expect(PromptDetector.detect(changed, agent: .codex)?.requestIdentity != original.requestIdentity)
        }
        let long = reportedCodexPermissionFixture.replacingOccurrences(of: "$ rg -n", with: "$ echo FIRST " + String(repeating: "long-command ", count: 450) + "; rg -n")
        let nextLong = long.replacingOccurrences(of: "echo FIRST", with: "echo SECOND")
        let first = PromptDetector.detect(long, agent: .codex)!
        let second = PromptDetector.detect(nextLong, agent: .codex)!
        try expectEqual(first.summary, second.summary, "The UI summary may be truncated")
        try expect(first.requestIdentity != second.requestIdentity, "Request identity must include command text outside the summary limit")
    }

    func testWrappedPermissionOptionsAndFooter() throws {
        for agent in [AgentKind.claude, .codex] {
            let heading = agent == .claude ? "Do you want to proceed?" : "Would you like to run the following command?"
            let options = "\n› 1. Yes, proceed\n     (y)\n  2. Yes, don't ask\n     again for this session (p)\n  3. No, and tell the agent\n     what to do differently (esc)\n\n"
            for footer in ["Press enter to confirm or esc to cancel", "Press enter to\nconfirm or esc to cancel", "Press enter\nto confirm or\nesc to cancel", "Enter to select\n· Esc to cancel", "Esc to\ncancel"] {
                let screen = heading + options + footer
                try expectEqual(PromptDetector.detect(screen, agent: agent)?.answer, "1", "\(agent): \(footer)")
                try expectEqual(PromptDetector.detect(screen, agent: agent)?.dialog, screen)
                try expectEqual(PromptDetector.detect(screen.replacingOccurrences(of: "\n", with: "\r\n"), agent: agent)?.dialog, screen)
                let selectedNo = screen.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  3.", with: "› 3.")
                try expectNil(PromptDetector.detect(selectedNo, agent: agent))
                try expectEqual(QuestionDetector.detect(selectedNo, agent: agent)?.phase, .approval)
                for suffix in ["\n› New input", "\nUnrelated output", "\nAnother instruction\nEsc to cancel"] {
                    try expectNil(PromptDetector.detect(screen + suffix, agent: agent))
                    try expectNil(QuestionDetector.detect(screen + suffix, agent: agent))
                }
            }
            try expectNil(PromptDetector.detect(heading + options, agent: agent))
            let differentTasks = heading + options.replacingOccurrences(of: "Yes, don't ask\n     again for this session (p)", with: "Yes, deploy to production (p)") + "Enter to\nselect"
            try expectNil(PromptDetector.detect(differentTasks, agent: agent))
            try expectNotNil(QuestionDetector.detect(differentTasks, agent: agent))
        }
        let question = "어떤 작업을 할까요?\n› 1. 미커밋 현황\n  2. PR 상태\n  3. 지정할\n     다른 작업\nEnter to select\n· Esc to cancel"
        try expectEqual(QuestionDetector.detect(question, agent: .claude)?.phase, .input)
        try expectNil(PromptDetector.detect(question, agent: .claude))
    }

    func testLongPermissionAndCanonicalUnicode() throws {
        try expectEqual(PromptDetector.detect(reportedCodexPermissionFixture, agent: .codex)?.answer, "1", "Reported Codex-only Terminal screenshot")
        let long = permissionFixture.replacingOccurrences(of: "  $ echo 한글", with: "  $ python <<'PY'\n" + String(repeating: "    print('한글')\n", count: 70) + "PY")
        try expectNotNil(PromptDetector.detect(long, agent: .codex))
        for rows in [299, 300, 301, 1200] {
            let large = permissionFixture.replacingOccurrences(of: "  $ echo 한글", with: "  $ python <<'PY'\n" + String(repeating: "    print('한글')\n", count: rows) + "PY")
            for frame in [large, NSAppleEventDescriptor(string: large).stringValue!] {
                let detected = PromptDetector.detect(frame, agent: .codex)
                try expectEqual(detected?.answer, "1", "A complete active permission with \(rows) body rows must remain detectable")
                try expectEqual(detected?.dialog, large, "The expanded search must retain all command bytes for final validation")
            }
            for incomplete in [
                large.components(separatedBy: "\n").dropFirst().joined(separator: "\n"),
                large.replacingOccurrences(of: "Enter to confirm or esc to cancel", with: ""),
                large + "\n› New instruction",
                "```text\n" + large,
                large.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2. No", with: "› 2. No")
            ] {
                try expect(PromptDetector.detect(incomplete, agent: .codex) == nil, "Length must never supply missing authorization evidence")
                try expectNil(PromptDetector.detect(NSAppleEventDescriptor(string: incomplete).stringValue!, agent: .codex))
            }
        }
        let edits = "Would you like to make the following edits?\n\nDescription: Apply proposed file edits\n" + String(repeating: "Destination: /fixture/long/path/file.swift\n", count: 1200) + "\n› 1. Yes, proceed (y)\n  2. Yes, and don't ask again for these files (a)\n  3. No, and tell Codex what to do differently (esc)\n\nPress enter to confirm or esc to cancel"
        try expectEqual(PromptDetector.detect(edits, agent: .codex)?.answer, "1")
        let context = JSContext()!
        context.setObject(edits, forKeyedSubscript: "current" as NSString)
        context.evaluateScript("var writes=[];var tab={tty:()=>'/dev/large',contents:()=>current,processes:()=>['codex']};function Application(){return {frontmost:()=>false,running:()=>true,windows:()=>[{tabs:()=>[tab]}],doScript:value=>writes.push(value)};}")
        let script = try TerminalAdapter.approvalScript(tty: "/dev/large", expectedScreen: edits, agent: .codex)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "sent")
        context.setObject(edits.replacingOccurrences(of: "file.swift", with: "other.swift"), forKeyedSubscript: "current" as NSString)
        try expectEqual(context.evaluateTerminalFixture(script)?.toString(), "screenChanged")
        try expectEqual(context.evaluateScript("writes.length")?.toInt32(), 1, "A long request cannot authorize different files")
        try expectEqual(PromptDetector.detect(permissionFixture, agent: .codex)?.dialog, PromptDetector.detect(permissionFixture.decomposedStringWithCanonicalMapping, agent: .codex)?.dialog)
        try expectNil(PromptDetector.detect(permissionFixture.replacingOccurrences(of: "Enter to confirm or esc to cancel", with: ""), agent: .codex))
        let a = PromptDetector.detect(claudePermissionFixture, agent: .claude)!
        let b = PromptDetector.detect(claudePermissionFixture.replacingOccurrences(of: "echo 한글", with: "echo other"), agent: .claude)!
        try expect(a.dialog != b.dialog, "Claude command content before the confirmation heading must be validated")
    }

    func testQuestionMenus() throws {
        for agent in [AgentKind.claude, .codex] {
            try expectEqual(QuestionDetector.detect(questionFixture, agent: agent)?.phase, .input)
            try expect(QuestionDetector.detect(questionFixture, agent: agent)?.summary.contains("테스트 환경") == true)
            try expectNil(PromptDetector.detect(questionFixture, agent: agent))
            try expectNil(QuestionDetector.detect(questionFixture + "\n› New instruction", agent: agent))
            try expectNil(QuestionDetector.detect("```\n" + questionFixture + "\n```", agent: agent))
        }
        let execution = permissionFixture.replacingOccurrences(of: "$ echo 한글", with: "Environment: local\nReason: Read the fixture?\n  $ echo 'fixture?'")
        let ambiguous = "• Ran fixture\n  └ fixture output\n    ```\n\n" + execution
        for screen in [execution, ambiguous] {
            let request = QuestionDetector.detect(screen, agent: .codex)
            try expectEqual(request?.phase, .approval)
            try expect(request?.summary.hasPrefix("Would you like to run the following command?") == true)
            try expectNil(TerminalChoiceQuestion.detect(screen, agent: .codex))
        }
        try expectNotNil(TerminalChoiceQuestion.detectPermission(execution, agent: .codex))
        try expectNil(PromptDetector.detect(ambiguous, agent: .codex))
        try expectNil(TerminalChoiceQuestion.detectPermission(ambiguous, agent: .codex))
        try expectEqual(QuestionDetector.detect(execution + "\n" + questionFixture, agent: .codex)?.phase, .input)
        let selectedNo = permissionFixture.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2. No", with: "› 2. No")
        try expectNil(PromptDetector.detect(selectedNo, agent: .codex))
        try expectEqual(QuestionDetector.detect(selectedNo, agent: .codex)?.phase, .approval)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-question-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        var session = AgentSession(id: "fixture", agent: .codex, pid: 42, started: "fixture", tty: "/dev/fixture", cwd: "/tmp", terminal: .vscode)
        session.channel = .vscodeScreen
        engine.updateDiscovery([session], records: [])
        try engine.setAutomatic(session.id, enabled: true)
        engine.receiveScreen(sessionID: session.id, raw: questionFixture, generation: "question")
        try expectEqual(engine.snapshot.sessions[0].phase, .input)
        try expect(engine.snapshot.sessions[0].pendingInTerminal)
        try expect(engine.snapshot.events.isEmpty, "A general answer must not be synthesized by auto-approval")
    }

    func testTerminalApprovalValidation() throws {
        func check(_ current: String, expected: String = permissionFixture, agent: AgentKind = .codex, processes: [String] = ["codex"], tty: String = "/dev/fixture", windows: String = "[{tabs: () => [tab]}]", delivery: String, writes: Int, input: String = "") throws {
            let context = JSContext()!
            context.setObject(current, forKeyedSubscript: "current" as NSString)
            context.setObject(processes, forKeyedSubscript: "processes" as NSString)
            context.setObject(tty, forKeyedSubscript: "tty" as NSString)
            context.evaluateScript("""
            var writes = [];
            var tab = {tty: () => tty, contents: () => current, processes: () => processes};
            function Application(id) { return {frontmost:()=>false,running: () => true, windows: () => \(windows), doScript: (value, options) => { if (options.in !== tab) throw Error('wrong target'); writes.push(value); }}; }
            """)
            let result = context.evaluateTerminalFixture(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: expected, agent: agent))
            try expectNil(context.exception)
            try expectEqual(result?.toString(), delivery)
            try expectEqual(context.evaluateScript("writes.length")?.toInt32(), Int32(writes))
            if writes > 0 { try expectEqual(context.evaluateScript("writes[0]")?.toString(), input) }
        }
        try check("Changed history\n" + permissionFixture.decomposedStringWithCanonicalMapping + "\n\n", expected: "Old history\n" + permissionFixture, delivery: "sent", writes: 1)
        try check(reportedCodexPermissionFixture, expected: reportedCodexPermissionFixture, delivery: "sent", writes: 1)
        try check(wrappedRedirectFixture, expected: wrappedRedirectFixture, delivery: "sent", writes: 1)
        let terminalInput = codexTerminalInputPermissionFixture
        let wrappedTerminalInput = terminalInput.replacingOccurrences(of: "terminal 75522?", with: "terminal\n75522?")
        for screen in [terminalInput, wrappedTerminalInput] {
            try check("Earlier output\n" + screen, expected: screen, delivery: "sent", writes: 1)
            for changed in [screen.replacingOccurrences(of: "75522?", with: "75523?"),
                            screen.replacingOccurrences(of: #"\u{4}"#, with: #"\u{3}"#),
                            screen.replacingOccurrences(of: "Environment: local", with: "Environment: remote"),
                            screen.replacingOccurrences(of: "may have changed", with: "has changed"),
                            screen.replacingOccurrences(of: "› 1.", with: "  1."), screen + "\nWorking…"] {
                try check(changed, expected: screen, delivery: "screenChanged", writes: 0)
            }
        }
        try check(claudeBashPermissionFixture, expected: claudeBashPermissionFixture, agent: .claude, processes: ["claude"], delivery: "sent", writes: 1)
        let toolPermission = "Allow preview?\nTool: preview\n› 1. Allow                   Run the tool and continue.\n  2. Allow for this session  Run the tool and remember this choice for this session.\n  3. Always allow            Run the tool and remember this choice for future tool calls.\n  4. Cancel                  Cancel this tool call\nEnter to submit or esc to cancel"
        try check(toolPermission, expected: toolPermission, delivery: "sent", writes: 1, input: "")
        try check(toolPermission.replacingOccurrences(of: "Tool: preview", with: "Tool: changed"), expected: toolPermission, delivery: "screenChanged", writes: 0)
        for changed in [permissionFixture.replacingOccurrences(of: "echo 한글", with: "echo changed"), permissionFixture.replacingOccurrences(of: "  $", with: " $"), permissionFixture.replacingOccurrences(of: "› 1.", with: "  1."), permissionFixture + "\n› Next input"] {
            try check(changed, delivery: "screenChanged", writes: 0)
        }
        try check(permissionFixture, processes: ["zsh"], delivery: "agentMissing", writes: 0)
        try check(permissionFixture, tty: "/dev/another", delivery: "missingTarget", writes: 0)
        try check(claudePermissionFixture.decomposedStringWithCanonicalMapping, expected: claudePermissionFixture, agent: .claude, processes: ["claude"], delivery: "sent", writes: 1)
        try check(claudePermissionFixture.replacingOccurrences(of: "echo 한글", with: "echo changed"), expected: claudePermissionFixture, agent: .claude, processes: ["claude"], delivery: "screenChanged", writes: 0)
        for agent in [AgentKind.claude, .codex] {
            let heading = agent == .claude ? "Do you want to proceed?" : "Would you like to run the following command?"
            let korean = heading + "\n❯ 1. 허용\n  2. 항상 허용\n  3. 거부\nEnter to confirm or esc to cancel"
            try check(korean.decomposedStringWithCanonicalMapping, expected: korean, agent: agent, processes: [agent.rawValue], delivery: "sent", writes: 1)
            let changed = korean.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "❯ 2.")
            try check(changed, expected: korean, agent: agent, processes: [agent.rawValue], delivery: "screenChanged", writes: 0)
        }
        // Terminal lists each native tab as a window and can list one it no longer resolves.
        // A tab listed behind it must still receive its input; nothing else is written.
        let unresolved = "{tabs: () => { const error = Error('Can’t get object. (-1728)'); error.errorNumber = -1728; throw error; }}"
        let closedTab = "{tty: () => { throw Error('closed tab (-1728)'); }}"
        try check(permissionFixture, windows: "[\(unresolved), {tabs: () => []}, {tabs: () => [\(closedTab), tab]}]", delivery: "sent", writes: 1)
        try check(permissionFixture, tty: "/dev/another", windows: "[\(unresolved), {tabs: () => [tab]}]", delivery: "missingTarget", writes: 0)
        // Denied automation still stops the search, and a failed write is never reported as unsent.
        let denied = "const error = Error('not authorized (-1743)'); error.errorNumber = -1743; throw error;"
        for (windows, write) in [("[{tabs: () => { \(denied) }}, {tabs: () => [tab]}]", "writes.push(value)"),
                                 ("[{tabs: () => [{tty: () => { \(denied) }}, tab]}]", "writes.push(value)"),
                                 ("[\(unresolved), {tabs: () => [tab]}]", "throw Error('write failed')")] {
            let context = JSContext()!
            context.setObject(permissionFixture, forKeyedSubscript: "current" as NSString)
            context.evaluateScript("""
            var writes = [];
            var tab = {tty: () => '/dev/fixture', contents: () => current, processes: () => ['codex']};
            function Application(id) { return {frontmost:()=>false,running: () => true, windows: () => \(windows), doScript: (value) => { \(write); }}; }
            """)
            context.evaluateTerminalFixture(try TerminalAdapter.approvalScript(tty: "/dev/fixture", expectedScreen: permissionFixture, agent: .codex))
            try expectNotNil(context.exception)
            try expectEqual(context.evaluateScript("writes.length")?.toInt32(), 0)
        }
    }

    func testTerminalConnectionLifecycle() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-connect-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        let probe = TerminalReadProbe()
        let record = ProcessDiscovery.parse("990061 1 ttys961 990061 990061 Tue Sep 22 15:00:00 2026 codex")[0]
        let session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
                                   tty: "/dev/ttys961", cwd: directory.path, terminal: .terminal)
        let adapter = ScreenHostAdapter(screens: { targets in
            _ = try probe.read()
            return TerminalSnapshot(screens: targets.map { TerminalScreen(tty: $0.tty, contents: "Working") })
        }, approve: { _, _, _ in .missingTarget }, reveal: { _ in nil })
        func subject() throws -> ApprovalEngine {
            let engine = try ApprovalEngine(paths: paths, processReader: { [record] }, screenAdapters: [.terminal: adapter])
            engine.updateDiscovery([session], records: [record])
            return engine
        }
        let initial = try subject()
        await initial.refreshTerminal()
        try expectEqual(probe.count, 0, "Never opt in without the user's connect action")
        await initial.connectTerminal()
        try expect(initial.snapshot.health.terminalRequested)
        try expect(initial.snapshot.health.terminalConnected)
        let restarted = try subject()
        try expect(restarted.snapshot.health.terminalRequested)
        await restarted.refreshTerminal()
        try expectEqual(probe.count, 2, "Reconnect on launch without asking for the same opt-in")
        probe.error = TerminalAdapterError.permissionDenied
        await restarted.refreshTerminal()
        try expectFalse(restarted.snapshot.health.terminalConnected)
        try expect(restarted.snapshot.health.terminalRequested)
        await restarted.refreshTerminal()
        try expectEqual(probe.count, 3, "Do not repeatedly request denied Automation permission")
        probe.error = nil
        await restarted.connectTerminal()
        try expectEqual(probe.count, 4)
        restarted.disconnectTerminal()
        let disconnected = try subject()
        await disconnected.refreshTerminal()
        try expectFalse(disconnected.snapshot.health.terminalRequested)
        try expectEqual(probe.count, 4, "An explicit disconnect must survive restart")
    }

    func testHookQuestionAndScreenFallback() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-hook-question-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: AppPaths(directory: directory))
        var payload: JSONObject = ["session_id": "fixture", "requestID": "start", "hook_event_name": "SessionStart"]
        _ = engine.handleHook(payload)
        try engine.setAutomatic("claude:fixture", enabled: true)
        payload["hook_event_name"] = "PreToolUse"; payload["tool_name"] = "AskUserQuestion"; payload["requestID"] = "question"
        payload["tool_input"] = ["questions": [["question": "어떤 환경을 사용할까요?", "options": [["label": "개발", "description": "로컬 실행"], ["label": "테스트", "description": "검증"]]]]]
        try expect(engine.handleHook(payload).isEmpty)
        var current = engine.snapshot.sessions[0]
        try expectEqual(current.phase, .input)
        try expect(current.pendingSummary?.contains("2. 테스트 — 검증") == true)
        try expect(current.pendingInTerminal)
        payload["hook_event_name"] = "PermissionRequest"; payload["requestID"] = "question-permission"
        try expect(engine.handleHook(payload).isEmpty)
        try expectEqual(engine.snapshot.sessions[0].phase, .input)
        engine.receiveScreen(sessionID: current.id, raw: claudePermissionFixture, generation: "screen", source: .terminalScreen)
        try expectEqual(engine.snapshot.sessions[0].channel, .hook, "Question ownership must not become permission approval")
        _ = engine.handleHook(["session_id": "fixture", "requestID": "answered", "hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion"])
        payload["hook_event_name"] = "Notification"; payload["notification_type"] = "permission_prompt"; payload["requestID"] = "network"; payload["message"] = "네트워크 권한 확인"; payload.removeValue(forKey: "tool_input"); payload.removeValue(forKey: "tool_name")
        _ = engine.handleHook(payload)
        engine.receiveScreen(sessionID: current.id, raw: claudePermissionFixture, generation: "screen", source: .terminalScreen)
        current = engine.snapshot.sessions[0]
        try expectEqual(current.channel, .terminalScreen, "A returned permission request can use a verified connected screen")
        try expectEqual(current.phase, .approval)
        payload["hook_event_name"] = "PermissionRequest"; payload["tool_name"] = "Bash"; payload["requestID"] = "allowed"
        try expectNotNil(engine.handleHook(payload)["hookSpecificOutput"])
        engine.receiveScreen(sessionID: current.id, raw: claudePermissionFixture, generation: "screen", source: .terminalScreen)
        try expectEqual(engine.snapshot.sessions[0].channel, .hook)
        try expectEqual(engine.snapshot.sessions[0].phase, .working, "Already-allowed hooks cannot approve a stale screen again")
    }
}

private final class TerminalReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var failure: Error?
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
    var error: Error? {
        get { lock.lock(); defer { lock.unlock() }; return failure }
        set { lock.lock(); defer { lock.unlock() }; failure = newValue }
    }
    func read() throws -> TerminalSnapshot {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        if let failure { throw failure }
        return TerminalSnapshot()
    }
}
