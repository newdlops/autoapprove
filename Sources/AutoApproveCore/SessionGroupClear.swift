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
    var processVerifiedBefore: Bool?
    var issuedAt: Date?
    public var verifiedAt: Date?
    public var phase: String = "waiting"
    public var detail: String?
    public var identityAttempts = 0
    public var terminal: Bool { ["completed", "failed", "needs_review"].contains(phase) }
    func identifies(_ session: AgentSession) -> Bool {
        runtimeID == session.id && pid == session.pid && started == session.started &&
            tty == session.tty && cwd == session.cwd && agent == session.agent.rawValue
    }
    public init(member: SessionGroupMember, live: SessionGroupLiveSession?) {
        memberID = member.id; runtimeID = live?.id ?? member.runtimeID ?? ""
        pid = live?.session.pid ?? 0; started = live?.session.started ?? ""; tty = live?.session.tty ?? ""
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
