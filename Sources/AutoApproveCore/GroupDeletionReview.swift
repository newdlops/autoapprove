import Foundation
import CoreFoundation

/// A review is persisted with its group question. Only its original live hook can authorize input.
package struct GroupDeletionReview: Codable, Equatable {
    let hookID: String
    let terminalID: String
    let risk: SystemCommandRisk
    let choices: [Int]

    package init?(hookID: String, terminal: TerminalChoiceQuestion, risk: SystemCommandRisk) {
        guard risk.allowsGroupDeletionReview else { return nil }
        // Persist permissions for the complete native labels before the inbox shortens them.
        choices = terminal.options.indices.filter { Self.isSingleDecision(terminal.options[$0]) }
        guard !choices.isEmpty else { return nil }
        self.hookID = hookID
        self.terminalID = terminal.id
        self.risk = risk
    }

    var heading: String {
        let target = risk.quotedTarget
        return "[삭제 판단 요청] \(risk.title) · \(risk.rule.rawValue) · 대상: \(target) · 사유: \(risk.rule.reason(target)). 판단이 애매하면 상위 구성원에게 ask_group_question으로 묻거나 상위 모델 또는 ask_user로 확인하세요. 답할 때 basis에 self 또는 escalated를 지정하세요."
    }

    package static func basis(_ object: JSONObject, for question: GroupWorkerQuestion, choice: Int) throws -> String? {
        guard question.deletionReview != nil else { return nil }
        guard object["questionID"] as? String == question.id else {
            throw RemoteHTTPError(409, "현재 삭제 판단 요청의 questionID를 지정해주세요.")
        }
        guard let basis = object["basis"] as? String, ["self", "escalated"].contains(basis) else {
            throw RemoteHTTPError(400, "삭제 판단 근거(basis)에 self 또는 escalated를 지정해주세요.")
        }
        guard question.deletionReview?.choices.contains(choice) == true else {
            throw RemoteHTTPError(400, "이번 요청만 허용하거나 거절하는 선택지를 지정해주세요.")
        }
        return basis
    }

    static func isSingleDecision(_ label: String) -> Bool {
        ["yes", "allow once", "allow this request", "no", "deny", "cancel"].contains(label.trimmingCharacters(in: .whitespaces).lowercased())
    }
}

extension SystemCommandRisk {
    var allowsGroupDeletionReview: Bool {
        disposition == .hold && !unresolved && [.home, .workdir, .repository].contains(rule) && target.hasPrefix("/") && target != "/"
    }
}

/// Retained in memory for this particular assigned tool call. A screen by itself cannot attest
/// to a Bash command's sandbox flags, assignment, process, or original conversation.
struct GroupDeletionHook {
    let hookID: String
    let assignment: UUID
    let groupID: UUID
    let parentID: UUID
    let workerID: UUID
    let assignedTask: String
    let workScope: String?
    let provider: String
    let cwd: String
    let command: String
    let detail: String?
    let risk: SystemCommandRisk

    init?(request: ClaudeHookRequest, task: SessionGroupAssignment, session: AgentSession, risk: SystemCommandRisk) {
        guard task.status == .working, task.isDelivered, task.sentAt <= Date(), task.workerSessionID == session.id,
              request.sessionID == session.id, session.agent == .claude, session.phase != .ended,
              let provider = session.providerID, provider.lowercased() == task.workerConversationID?.lowercased(),
              request.payload["session_id"] as? String == provider,
              let toolID = request.payload["tool_use_id"] as? String, !toolID.isEmpty,
              request.tool == "Bash", request.payload["cwd"] as? String == session.cwd, session.cwd.hasPrefix("/"),
              risk.allowsGroupDeletionReview, let input = request.payload["tool_input"] as? JSONObject,
              Set(input.keys).isSubset(of: ["command", "description", "timeout", "run_in_background", "dangerouslyDisableSandbox"]),
              ["run_in_background", "dangerouslyDisableSandbox"].allSatisfy({ key in
                  guard let flag = input[key] else { return true }
                  guard let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
                  return !number.boolValue
              }), let command = input["command"] as? String, !command.contains(where: \.isNewline),
              !command.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        self.provider = provider
        self.cwd = session.cwd
        self.command = command
        detail = input["description"] as? String
        self.risk = risk
        assignment = task.id
        groupID = task.groupID
        parentID = task.parentMemberID
        workerID = task.workerMemberID
        assignedTask = task.task
        workScope = task.workScope
        hookID = PromptDetector.fingerprint(provider + ":" + toolID + ":" + request.fingerprint)
    }

    func review(task: SessionGroupAssignment, session: AgentSession, prompt: ApprovalPrompt,
                terminal: TerminalChoiceQuestion) -> GroupDeletionReview? {
        guard task.id == assignment, task.groupID == groupID, task.parentMemberID == parentID, task.workerMemberID == workerID,
              task.workScope == workScope, task.task == assignedTask, task.isDelivered, task.status == .working, task.workerSessionID == session.id,
              task.workerConversationID?.lowercased() == provider.lowercased(), session.providerID == provider,
              session.agent == .claude, session.cwd == cwd, prompt.hasRequestBoundary,
              Self.matchesPanel(prompt.dialog, command: command, detail: detail),
              let operand = FileDeletionCommand.singleLiteralRemoval(command, cwd: cwd),
              let target = FileDeletionCommand.physicalPath(operand.hasPrefix("/") ? operand : (cwd as NSString).appendingPathComponent(operand)),
              target == risk.target, target != "/", target != GuardPaths.current.home, risk.quotedTarget.count <= 360,
              SystemCommandRisk.detect(tool: "Bash", input: ["command": command], cwd: cwd) == risk else { return nil }
        let scope = task.workScope?.trimmingCharacters(in: .whitespacesAndNewlines)
        let assignedRoot = scope.flatMap { $0.isEmpty ? nil : $0 } ?? cwd
        guard assignedRoot.hasPrefix("/"), let root = FileDeletionCommand.physicalPath(assignedRoot), root != "/",
              let home = FileDeletionCommand.physicalPath(GuardPaths.current.home), root != home, !home.hasPrefix(root + "/"),
              target == root || target.hasPrefix(root + "/") else { return nil }
        return GroupDeletionReview(hookID: hookID, terminal: terminal, risk: risk)
    }

    private static func matchesPanel(_ raw: String, command: String, detail: String?) -> Bool {
        let rows = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let heading = rows.lastIndex(of: "Do you want to proceed?"),
              let start = rows[..<heading].lastIndex(of: "Bash command") else { return false }
        let body = Array(rows[(start + 1)..<heading])
        return body == [command] || detail.map { body == [command, $0] } == true
    }
}
