import Foundation

public struct SessionGroupClearTarget: Codable, Equatable, Sendable {
    public var memberID: UUID
    public var runtimeID: String
    public var pid: Int32
    public var started: String
    public var tty: String
    public var cwd: String
    public var agent: String
    public var providerHome: String?
    public var beforeID: String
    public var savedID: String
    public var afterID: String?
    var retryModelAt: Date?
    // Keep the original key so a clear issued by an older build can resume.
    var retainedModel: String?
    var retainedReasoningEffort: String?
    var retainedServiceTier: String?
    var retainedSettings: TerminalProfileExecutionSettings {
        get { .init(model: retainedModel, reasoningEffort: retainedReasoningEffort, serviceTier: retainedServiceTier) }
        set {
            retainedModel = newValue.model
            retainedReasoningEffort = newValue.reasoningEffort
            retainedServiceTier = newValue.serviceTier
        }
    }
    var observedManualClear: Bool?
    var processVerifiedBefore: Bool?
    // Set only by a new self-clear request after an uncertain write.
    var retryLeaderClearIfUnchanged: Bool?
    var originalTerminal: TerminalKind?
    var verificationResumedAt: Date?
    var issuedAt: Date?
    public var verifiedAt: Date?
    public var phase: String = "waiting"
    public var detail: String?
    public var identityAttempts = 0
    var dispatched: Bool {
        issuedAt != nil || (phase == "completed" && afterID.flatMap(UUID.init(uuidString:)) != nil)
    }
    // A local approval switch can verify that the old conversation is still
    // current. This is NOT a clear completion or permission to retry the write.
    var reconfirmedBeforeAt: Date?
    var unconfirmedPreviousID: UUID? {
        guard phase == "needs_review", afterID == nil, issuedAt != nil, processVerifiedBefore == true,
              let before = UUID(uuidString: beforeID), before == UUID(uuidString: savedID) else { return nil }
        return before
    }
    var excludesPreviousConversation: Bool {
        if let issuedAt, let reconfirmedBeforeAt, reconfirmedBeforeAt > issuedAt,
           unconfirmedPreviousID != nil { return false }
        return dispatched
    }
    var awaitingModelReview: Bool { phase == "needs_review" && afterID != nil && !retainedSettings.isEmpty }
    public var terminal: Bool { ["completed", "failed", "needs_review"].contains(phase) }
    func identifies(_ session: AgentSession) -> Bool {
        runtimeID == session.id && pid == session.pid && started == session.started &&
            tty == session.tty && (originalTerminal == nil || originalTerminal == session.terminal) &&
            (dispatched || cwd == session.cwd) && agent == session.agent.rawValue
    }
    func leaderHandoffPrompt() -> String? {
        let file = URL(fileURLWithPath: cwd).appendingPathComponent("LEADER_HANDOFF.md")
        let hasHandoff = (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        let goal = agent == AgentKind.codex.rawValue ? providerHome.flatMap { try? CodexGoalTransport.readDatabase(home: $0, threadID: beforeID) } : nil
        guard hasHandoff || goal?.status == .active else { return nil }
        var prompt = "그룹장 자기 초기화가 완료되었습니다."
        if hasHandoff { prompt += " 현재 작업 폴더의 LEADER_HANDOFF.md를 먼저 읽고 배정한 과제와 다음 할 일을 확인하세요." }
        if let goal {
            guard [.active, .paused].contains(goal.status) else { return nil }
            // A new Goal has fresh counters. Carry only the unspent token budget.
            if let budget = goal.tokenBudget {
                guard budget > goal.tokensUsed else { return nil }
                prompt += " 새 Goal의 토큰 예산은 남은 \(budget - goal.tokensUsed)개입니다."
            }
            prompt += " 이전 대화 \(beforeID)의 목표를 그대로 이어가세요."
            if prompt.count + goal.objective.count + 150 <= SessionGroupOrchestration.maximumTaskLength {
                prompt += " 목표 문장은 다음과 같습니다. " + goal.objective
            }
        }
        return prompt + " 새 대화에 같은 Goal이 이미 있으면 이어서 진행하고, 없으면 같은 목표로 Goal을 만든 뒤 그룹 작업을 계속하세요."
    }
    public init(member: SessionGroupMember, live: SessionGroupLiveSession?) {
        memberID = member.id; runtimeID = live?.id ?? member.runtimeID ?? ""
        pid = live?.session.pid ?? 0; started = live?.session.started ?? ""; tty = live?.session.tty ?? ""
        originalTerminal = live?.session.terminal
        cwd = live?.session.cwd ?? member.cwd; agent = member.agent.rawValue; providerHome = live?.providerHome ?? member.providerHome
        beforeID = member.conversationID; savedID = member.conversationID
        if live == nil { phase = "failed"; detail = "원래 터미널 연결을 확인하지 못했습니다." }
    }
    public var json: JSONObject {
        ["memberID": memberID.uuidString, "agent": agent, "phase": phase,
         "beforeConversationID": beforeID, "conversationID": afterID as Any? ?? NSNull(),
         "detail": detail as Any? ?? NSNull()]
    }
}

public struct SessionGroupClearOperation: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var groupID: UUID
    public var callerMemberID: UUID
    public var selectedMemberID: UUID?
    var memberRequests: [UUID: UUID]?
    public var createdAt: Date
    public var targets: [SessionGroupClearTarget]
    public var done: Bool { targets.allSatisfy(\.terminal) }
    public init(id: UUID, groupID: UUID, callerMemberID: UUID, targets: [SessionGroupClearTarget], selectedMemberID: UUID? = nil) {
        self.id = id; self.groupID = groupID; self.callerMemberID = callerMemberID; createdAt = Date(); self.targets = targets
        self.selectedMemberID = selectedMemberID
    }
    func includes(request: UUID) -> Bool { id == request || memberRequests?[request] != nil }

    func receipt(for request: UUID) -> JSONObject {
        guard let member = memberRequests?[request] else { return json }
        var view = self
        view.id = request
        view.selectedMemberID = member
        view.targets = targets.filter { $0.memberID == member }
        var result = view.json
        result["activeRequestID"] = id.uuidString
        return result
    }

    public var json: JSONObject {
        ["requestID": id.uuidString, "groupID": groupID.uuidString, "done": done,
         "scope": selectedMemberID == nil ? "group" : "member", "memberID": selectedMemberID?.uuidString as Any? ?? NSNull(),
         "status": !done ? "running" : targets.allSatisfy({ $0.phase == "completed" }) ? "completed" : "needs_review",
         "newConversationID": (selectedMemberID != nil && targets.count == 1 && targets[0].phase == "completed" ? targets[0].afterID : nil) as Any? ?? NSNull(),
         "updated": targets.filter { $0.phase == "completed" }.count, "total": targets.count,
         "members": targets.map(\.json), "transport": "local_terminal", "networkRequired": false]
    }
}
