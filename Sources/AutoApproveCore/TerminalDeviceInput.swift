import Foundation
import Darwin
import TerminalInputSupport

public enum TerminalDeviceInput {
    public static func deliverBackground(target: ScreenTarget, screen: String, agent: AgentKind, input: RemoteTerminalInput,
        captureIdentity: @escaping @Sendable (Int32) throws -> TTYInputIdentity = { try TTYInputIdentity.capture(pid: $0) },
        run: (@Sendable (String) throws -> String)? = nil) throws -> TerminalDelivery {
        try input.validate()
        if let step = input.claudeSetting {
            guard agent == .claude, step.accepts(input, screen: screen) else { return .screenChanged }
            // doScript adds one Return. An empty payload confirms only this
            // transaction's selected model in the original tab.
            let text = input.kind == .enter ? "" : RemoteTerminalInput.bracketedPaste(input.text)
            return try writeToTab(target: target, screen: screen, agent: agent, text: text, uniqueTab: true,
                                  claudeSetting: true, captureIdentity: captureIdentity, run: run)
        }
        if input.kind == .choice {
            guard agent == .codex, let question = TerminalChoiceQuestion.detect(screen, agent: agent),
                  let movement = question.backgroundSelection(for: input.text) else { return .screenChanged }
            return try writeToTab(target: target, screen: screen, agent: agent, text: movement, uniqueTab: true, captureIdentity: captureIdentity, run: run)
        }
        if input.kind == .enter && !input.isRelay {
            // Only the engine's exact-draft verifier uses a non-relay background Return.
            let markers = agent == .codex ? "›»" : "❯"
            let tail = PromptDetector.normalizedLines(screen).map { $0.trimmingCharacters(in: .whitespaces) }
            guard agent != .shell, let line = tail.last(where: { $0.first.map(markers.contains) == true }),
                  line.dropFirst().trimmingCharacters(in: .whitespaces).hasPrefix("/"),
                  !RemoteMessageReadiness.hasMenu(screen, agent: agent) else { return .screenChanged }
            return try writeToTab(target: target, screen: screen, agent: agent, text: "", checkTargetTyping: true,
                                  captureIdentity: captureIdentity, run: run)
        }
        if [.eraseLine,.escape].contains(input.kind) {
            guard let pid = target.sourcePID, let identity = target.sourceIdentity,
                  let current = try? captureIdentity(pid), identity.sameProcess(as: current),
                  current.processGroup == current.foregroundGroup else { return .agentMissing }
            let latest = try TerminalAdapter.screens(ttys:[target.tty], includeCursor:false, includeTitles:false, purpose:.validation)
            guard latest.screens.first(where: { $0.tty == target.tty })?.contents == screen else { return .screenChanged }
            return try TerminalKeyboard.deliver(target:target, expected:screen, agent:agent,
                input:.init(kind:input.kind, relay:true), environment:try .live(sourcePID:pid))
        }
        let codexReady = agent == .codex && CodexProgressScreen.emptyComposer(screen)
        let claudeCommand = agent == .claude && TerminalSlashCommand.commandName(in: input.text) != nil &&
            ClaudeComposerReadiness.isEmpty(screen) && ActivityDetector.detect(screen,agent:agent).phase != .working
        let changesSettings = [.claude, .agy].contains(agent) && ["model", "effort", "fast"].contains(TerminalSlashCommand.commandName(in: input.text) ?? "")
        let agyReady = agent == .agy && (changesSettings ? LiveSessionSetting.emptyAgyComposer(screen) : AgyComposerReadiness.isEmpty(screen))
        guard [.message, .submit].contains(input.kind), codexReady || claudeCommand || agyReady,
              !RemoteMessageReadiness.hasMenu(screen, agent: agent) else { return .agentMissing }
        let checkTargetTyping = claudeCommand || (agyReady && ActivityDetector.detect(screen, agent: .agy).phase == .idle)
            || (codexReady && (["/status", "/pwd"].contains(input.text) || CodexProgressScreen.ready(screen)))
        // Terminal.doScript appends the Return outside this paste.
        let text = claudeCommand && input.text == "/clear" ? input.text : RemoteTerminalInput.bracketedPaste(input.text)
        // Require the same unambiguous tab when opening a modal as when closing it.
        let opensStatus = agent == .codex && input.text == "/status"
        let uniqueTab = opensStatus || changesSettings
        return try writeToTab(target: target, screen: screen, agent: agent, text: text,
                              uniqueTab: uniqueTab, checkTargetTyping: !uniqueTab && checkTargetTyping,
                              captureIdentity: captureIdentity, run: run)
    }

    static func deliverMemberInterrupt(target: ScreenTarget, screen: String, agent: AgentKind, input: RemoteTerminalInput,
        captureIdentity: @escaping @Sendable (Int32) throws -> TTYInputIdentity = { try TTYInputIdentity.capture(pid: $0) },
        run: (@Sendable (String) throws -> String)? = nil) throws -> TerminalDelivery {
        guard input.kind == .escape, !input.isRelay, input.text.isEmpty,
              GroupMemberInterrupt.ready(screen, agent: agent) else { return .screenChanged }
        // Other CLIs may interpret the CR appended by doScript as a submission.
        // The native path checks the selected tab and never changes focus.
        guard agent == .codex else {
            return try deliver(target: target, agent: agent, input: input, screen: screen, captureIdentity: captureIdentity)
        }
        return try writeToTab(target: target, screen: screen, agent: agent, text: "\u{1b}[27u", uniqueTab: true,
                              codexInterrupt: true, captureIdentity: captureIdentity, run: run)
    }

    static func deliverBackgroundStatus(target: ScreenTarget, screen: String, agent: AgentKind, input: RemoteTerminalInput,
        captureIdentity: @Sendable (Int32) throws -> TTYInputIdentity = { try TTYInputIdentity.capture(pid: $0) },
        run: (@Sendable (String) throws -> String)? = nil) throws -> TerminalDelivery {
        guard agent == .codex, !input.isRelay, input.text.isEmpty,
              let page = CodexStatusIdentity.modalPage(screen) else { return .screenChanged }
        let sequence: String
        switch input.kind {
        case .left where page == .overview: sequence = "\u{1b}[D"
        // Terminal.doScript appends CR. A bare ESC followed by CR can be
        // interpreted as Alt+Enter. CSI-u encodes Escape unambiguously.
        case .escape: sequence = "\u{1b}[27u"
        default: return .screenChanged
        }
        return try writeToTab(target: target, screen: screen, agent: agent, text: sequence, uniqueTab: true,
                              captureIdentity: captureIdentity, run: run)
    }

    static func submitGoalDraft(target: ScreenTarget, screen: String) throws -> TerminalDelivery {
        guard CodexResumeCheck.draftVisible(screen, text: CodexCapacityStop.goalResumeText),
              CodexResumeCheck.goalStalled(CodexResumeCheck.rows(screen)) else { return .screenChanged }
        return try writeToTab(target: target, screen: screen, agent: .codex, text: "",
                              captureIdentity: { try TTYInputIdentity.capture(pid: $0) }, run: nil)
    }

    private static func writeToTab(target: ScreenTarget, screen: String, agent: AgentKind, text: String, uniqueTab: Bool = false, checkTargetTyping: Bool = false,
                                   codexInterrupt: Bool = false, claudeSetting: Bool = false,
                                   captureIdentity: @Sendable (Int32) throws -> TTYInputIdentity,
                                   run: (@Sendable (String) throws -> String)?) throws -> TerminalDelivery {
        guard let pid = target.sourcePID, target.jobPIDs.contains(pid), let original = target.sourceIdentity,
              original.pid == pid, original.processStart == target.sourceStarted,
              let current = try? captureIdentity(pid), current.sameProcess(as: original),
              current.uid == getuid(), current.effectiveUID == geteuid(), current.processGroup == current.foregroundGroup else {
            return .agentMissing
        }
        let data = try AutomationScript.literal(["tty": target.tty, "screen": screen,
            "text": text, "agent": agent.rawValue] as JSONObject)
        let focusGuard: String
        if uniqueTab { focusGuard = "if (inputHeld(target.tty)) return 'focusHeld';" }
        else if checkTargetTyping {
            focusGuard = "if (inputHeld(target.tty) || (matches.length !== 1 && !preservesSelection(target.tty))) return 'focusHeld';"
        } else { focusGuard = "if (!preservesSelection(target.tty)) return 'focusHeld';" }
        // The Codex spinner and elapsed time change between the two Apple
        // Events. Keep all other text, including the Esc hint, identical.
        let working = codexInterrupt ? #"""
        const compare = value => normalize(value).split('\n').map(line =>
          /\([^()]*\besc to interrupt\b[^()]*\)\s*$/i.test(line)
            ? line.replace(/^(\s*)[•◦\u2800-\u28ff](?=\s)/u,'$1•').replace(/\(\d+(?:\.\d+)?s (?=• esc to interrupt\)\s*$)/i,'(time ')
            : line).join('\n');
        """# : claudeSetting ? #"""
        const compare = value => normalize(value).split('\n').map(line =>
          line.replace(/^(\s*)[·✢✳✶✻✽✼](\s+[^()]+…) \(\d+(?:m \d+)?s(?: · [↑↓↕] [\d.,k]+ tokens?)?\)(\s*)$/u, '$1·$2$3')
        ).join('\n');
        """# : "const compare = normalize;"
        let script = """
        (() => {
          const app = Application('com.apple.Terminal'), target = \(data);
          \(uniqueTab ? AutomationScript.terminalTypingGuard : AutomationScript.terminalSelectionGuard)
          const normalize = value => String(value).normalize('NFC').replace(/\\r\\n?/g, '\\n');
          \(working)
          if (!app.running()) return 'missingTarget';
          \(checkTargetTyping ? AutomationScript.terminalTypingGuard : "")
          \(TerminalProfileScriptQueries.inputTabs)
          const candidates = inputTabs(target.tty, \(uniqueTab));
          // Closed windows may retain this recycled tty and its transcript, but no jobs.
          const matches = candidates.length > 1 ? candidates.filter(t => t.tty() === target.tty && t.processes().length > 0) : candidates;
          if (!matches.length || (\(uniqueTab) && matches.length !== 1)) return 'missingTarget';
          for (const alias of matches.slice(1)) {
            if (String(alias.tty()) !== target.tty || normalize(alias.contents()) !== normalize(target.screen)) return 'screenChanged';
            if (!alias.processes().some(name => String(name).toLowerCase().includes(target.agent))) return 'agentMissing';
          }
          const tab = matches[0];
          if (String(tab.tty()) !== target.tty) return 'missingTarget';
          if (compare(tab.contents()) !== compare(target.screen)) return 'screenChanged';
          if (!tab.processes().some(name => String(name).toLowerCase().includes(target.agent))) return 'agentMissing';
          \(focusGuard)
          if (String(tab.tty()) !== target.tty || compare(tab.contents()) !== compare(target.screen)) return 'screenChanged';
          \(uniqueTab || checkTargetTyping ? "if (inputHeld(target.tty)) return 'focusHeld';" : "")
          app.doScript(target.text, {in: tab});
          return 'sent';
        })();
        """
        let result = try run?(script) ?? AutomationScript.run(script, app: "Terminal", denied: .permissionDenied, timeout: 25)
        if result == "focusHeld" {
            let message = uniqueTab ? "원래 탭의 키보드 사용 상태를 확인한 뒤 답변을 전달할 수 있습니다." : "다른 Terminal 창이나 탭의 포커스를 유지하기 위해 입력을 보류했습니다."
            throw RemoteHTTPError(409, message,
                diagnostics: ["delivery":"not_started", "reason":"terminal_focus"])
        }
        guard let delivered = TerminalDelivery(rawValue: result) else {
            throw RemoteHTTPError(409, "백그라운드 전달 결과를 확인하지 못했습니다. 중복 전송하지 말고 대상 입력을 확인해주세요.", diagnostics: ["delivery": "unknown"])
        }
        return delivered
    }

    static func restartEscape(target: ScreenTarget, agent: AgentKind) throws -> TerminalDelivery {
        guard let pid = target.sourcePID, let identity = try? TTYInputIdentity.capture(pid: pid),
              identity.processStart == target.sourceStarted, identity.processGroup == identity.foregroundGroup,
              identity.uid == getuid(), identity.effectiveUID == geteuid() else { return .agentMissing }
        let environment = try TerminalKeyboard.Environment.live(sourcePID: pid)
        return try TerminalKeyboard.deliver(target: target, expected: "", agent: agent, input: .init(kind: .escape, relay: true),
            environment: environment, timeout: 0.8)
    }

    public static let unavailableBeforeInputMessage = "Mac의 손쉬운 사용에서 AutoApprove의 직접 입력 권한을 허용해주세요."
    public static func deliver(target: ScreenTarget, agent: AgentKind, input: RemoteTerminalInput, screen: String = "",
                               environment: TerminalKeyboard.Environment? = nil,
                               captureIdentity: @escaping @Sendable (Int32) throws -> TTYInputIdentity = { try TTYInputIdentity.capture(pid:$0) }) throws -> TerminalDelivery {
        let startedAt=RemoteTerminalPerformance.now
        var succeeded=false
        defer {RemoteTerminalPerformance.shared.observe(.inputDelivery,elapsed:RemoteTerminalPerformance.now-startedAt,succeeded:succeeded)}
        try input.validate()
        guard let pid = target.sourcePID, let started = target.sourceStarted, target.jobPIDs.contains(pid),
              let original = target.sourceIdentity, original.pid == pid, original.processStart == started else { return .agentMissing }
        let valid: @Sendable () -> Bool = {
            guard let current = try? captureIdentity(pid) else { return false }
            return current.sameProcess(as:original) && current.uid == getuid() && current.effectiveUID == geteuid()
                && current.processGroup == current.foregroundGroup
        }
        guard valid() else { return .agentMissing }
        let environment = try environment ?? TerminalKeyboard.Environment.live(sourcePID:pid)
        var keyboard = environment
        keyboard.postPair = { owner, down, up in
            guard valid() else { throw RemoteHTTPError(409,"원본 CLI의 실행 식별자나 전경 작업이 바뀌어 입력하지 않았습니다.") }
            try environment.postPair(owner,down,up)
        }
        let result=try TerminalKeyboard.deliver(target:target,expected:screen,agent:agent,input:input,environment:keyboard)
        succeeded=result == .sent
        return result
    }
}
