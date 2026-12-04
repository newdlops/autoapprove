import Foundation

/// Immutable detector results may cross from a host's reader to the UI actor.
/// Prepared scrollback rows are confined to this initializer and never cached.
struct ScreenAnalysis: Sendable {
    /// Preserve the existing cache budget without retaining another copy of
    /// the terminal frame; ApprovalEngine already owns the observed source.
    let sourceByteCount: Int
    let agent: AgentKind
    let prompt: ApprovalPrompt?
    let fencedCodexPrompt: ApprovalPrompt?
    let request: PendingScreenRequest?
    let permissionHold: (reason: String, fingerprint: String)?
    let claudeFeedback: String?
    let automaticChoice: TerminalChoiceQuestion?
    let activity: ActivityObservation
    let blockedGoalReason: String?
    let capacityStop: CodexCapacityStop?
    let fingerprint: String

    init(raw: String, agent: AgentKind) {
        let lines = DetectionLines(raw)
        self.agent = agent
        let mayHaveInteractiveRows = lines.mayContainInteractiveRows(agent: agent)
        let prompt: ApprovalPrompt? = mayHaveInteractiveRows ? PromptDetector.detect(raw, agent: agent, prepared: lines) : nil
        self.prompt = prompt
        let activityTail = agent == .shell ? [] : ActivityDetector.nonemptyTail(raw)
        claudeFeedback = agent == .claude && prompt == nil ? ClaudeComposerReadiness.feedbackToDismiss(raw, tail: activityTail) : nil
        let activity = ActivityDetector.detect(raw, agent: agent, preparedTail: activityTail, permissionPrompt: { prompt != nil })
        self.activity = activity
        let stop = CodexCapacityStop.detect(raw, agent: agent, activity: activity, prepared: lines)
        capacityStop = stop
        fencedCodexPrompt = (agent == .codex && prompt == nil && stop == nil && mayHaveInteractiveRows)
            ? PromptDetector.detectServerVerifiedCodex(raw, prepared: lines) : nil
        if agent == .codex, activityTail.contains(where: { $0.contains("Goal") }),
           CodexResumeCheck.goalStalled(lines.trimmed), let composer = lines.trimmed.lastIndex(where: CodexResumeCheck.isComposer) {
            let paragraph = lines.trimmed[..<composer].reversed().drop(while: { $0.isEmpty }).prefix(while: { !$0.isEmpty }).reversed()
            if let stop, stop.kind != .goalBlocked { blockedGoalReason = String(stop.error.prefix(400)) }
            else if let first = paragraph.first, first.hasPrefix("• ") || first.hasPrefix("■ ") {
                blockedGoalReason = String(paragraph.joined(separator: " ").dropFirst(2).prefix(400))
            } else { blockedGoalReason = "화면에 구체적인 차단 사유가 표시되지 않았습니다." }
        } else { blockedGoalReason = nil }
        let request: PendingScreenRequest?
        if claudeFeedback != nil {
            request = PendingScreenRequest(phase: .input, summary: "Claude 피드백 요청")
        } else if mayHaveInteractiveRows, prompt == nil, stop == nil {
            if let detected = QuestionDetector.detect(agent: agent, prepared: lines) { request = detected }
            else if let clipped = QuestionDetector.clippedPermission(agent: agent, prepared: lines) { request = clipped }
            else if agent == .codex, TerminalChoiceQuestion.hasCodexOverlay(prepared: lines) {
                let question = TerminalChoiceQuestion.detect(raw, agent: agent, prepared: lines,
                    permissionPrompt: prompt, request: nil)?.question
                request = PendingScreenRequest(phase: .input, summary: question ?? "Codex가 질문의 답변을 기다리고 있습니다. 원본 입력란에서 답변해주세요.")
            } else { request = nil }
        } else { request = nil }
        self.request = request
        permissionHold = agent == .codex && request?.phase == .approval ? PromptDetector.codexPermissionHold(lines) : nil
        if agent != .shell, prompt == nil, stop == nil, request?.phase == .input,
           let request, AutomaticQuestionDecision.mentionsModel(request.summary) || (agent == .codex && raw.contains("Question 1/1")),
           let choice = TerminalChoiceQuestion.detect(raw, agent: agent, prepared: lines, permissionPrompt: prompt, request: request),
           choice.automaticIndex() != nil {
            automaticChoice = choice
        } else { automaticChoice = nil }
        fingerprint = activity.phase == .idle ? ActivityDetector.readinessFingerprint(tail: activityTail) : ""
        sourceByteCount = lines.sourceByteCount
    }

}
