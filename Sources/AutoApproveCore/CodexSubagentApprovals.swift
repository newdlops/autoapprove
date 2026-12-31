import Foundation

public struct CodexThreadActivity: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var phase: SessionPhase
    var notLoaded: Bool? = nil
}

public struct CodexActivitySnapshot: Codable, Equatable, Sendable {
    public var observedAt: Date
    public var parent: CodexThreadActivity
    public var children: [CodexThreadActivity]
    // The local guard consumes confirmed live directories. They do not belong
    // in remote status responses or in a restored session snapshot.
    var liveDirectories: Set<String> = []
    private enum CodingKeys: String, CodingKey { case observedAt, parent, children }

    func hasNewApproval(since previous: Self?) -> Bool {
        if parent.phase == .approval && previous?.parent.phase != .approval { return true }
        guard children.contains(where: { $0.phase == .approval }) else { return false }
        let waiting = Set((previous?.children ?? []).lazy.filter { $0.phase == .approval }.map(\.id))
        return children.contains { $0.phase == .approval && !waiting.contains($0.id) }
    }

    var phase: SessionPhase {
        let phases = [parent.phase] + children.map(\.phase)
        for phase: SessionPhase in [.input, .approval, .working, .unknown] {
            if phases.contains(phase) { return phase }
        }
        return .idle
    }
    var summary: String {
        let unloaded = children.filter { $0.notLoaded == true }.count
        let counts = Dictionary(grouping: children.filter { $0.notLoaded != true }, by: \.phase)
        var parts = [SessionPhase.working, .approval, .input, .idle, .unknown].compactMap { phase -> String? in
            guard let count = counts[phase]?.count else { return nil }
            return "\(phase.title) \(count)개"
        }
        if unloaded > 0 { parts.append("서버에 로드되지 않음 \(unloaded)개") }
        return "부모 \(parent.phase.title) · 서브에이전트 " + (parts.isEmpty ? "없음" : parts.joined(separator: " · "))
    }
}


public struct CodexApprovalBinding: Codable, Equatable, Sendable {
    public var threadID: String
    public var title: String
    public var status: String
    // A binding without provenance was stored by a previous version. Treat it as pinned.
    public var discovered: Bool?
    public init(threadID: String, title: String, status: String = "승인 연결을 확인하고 있습니다…", discovered: Bool = false) {
        self.threadID = threadID; self.title = title; self.status = status; self.discovered = discovered
    }
}

public struct CodexSubagentRow: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let status: String
}

package struct FencedCodexVerification: Equatable, Sendable {
    package let home: String
    package let threadID: String
    package let turnID: String
    package let itemID: String
    package let serverCommand: String?
    package let serverCommandCWD: String?
    package init(home: String, threadID: String, turnID: String, itemID: String,
                 serverCommand: String? = nil, serverCommandCWD: String? = nil) {
        self.home = home; self.threadID = threadID; self.turnID = turnID; self.itemID = itemID
        self.serverCommand = serverCommand; self.serverCommandCWD = serverCommandCWD
    }
}

struct CodexServerApproval {
    let id: Any
    let key: String
    let threadID: String
    let summary: String
    let request: String
    let risk: SystemCommandRisk?
    let result: JSONObject
    let commandCheck: (text: String, cwd: String, owner: String, knownDirectories: Set<String>)?

    func unchangedDeletionRisk(in paths: GuardPaths) -> Bool {
        guard let commandCheck else { return true }
        let live = (paths.references?.liveDirectories ?? []).union(commandCheck.knownDirectories)
        let fresh = paths.withSessionDirectories(requesting: commandCheck.owner, live: live)
        return GuardPaths.$current.withValue(fresh) { SystemCommandRisk.detect(commandCheck.text, cwd: commandCheck.cwd) } == risk
    }

    /// Only supported approval RPCs are eligible. Never interpret an ordinary
    /// question, tool invocation or mandatory human review as an approval.
    static func parse(_ object: JSONObject, threads: [String: JSONObject], fileItem: JSONObject? = nil,
                      guardPaths: GuardPaths = .current, liveDirectories: Set<String> = [],
                      guarded: (SystemCommandRisk, String) -> Void = { _, _ in }) -> Self? {
        guard let p = object["params"] as? JSONObject, let id = p["threadId"] as? String,
              let cwd = threads[id]?["cwd"] as? String else { return nil }
        let directories = liveDirectories.union(threads.values.compactMap { $0["cwd"] as? String })
            .union(guardPaths.references?.liveDirectories ?? [])
        let context = guardPaths.withSessionDirectories(requesting: cwd, live: directories)
        return GuardPaths.$current.withValue(context) { parseInContext(object, threads: threads, fileItem: fileItem, guarded: guarded) }
    }

    private static func parseInContext(_ object: JSONObject, threads: [String: JSONObject], fileItem: JSONObject?, guarded: (SystemCommandRisk, String) -> Void) -> Self? {
        guard let id = object["id"], let rpcKey = CodexQueueConnection.requestKey(id),
              let method = object["method"] as? String, let p = object["params"] as? JSONObject,
              let thread = p["threadId"] as? String, let metadata = threads[thread],
              let cwd = metadata["cwd"] as? String,
              let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        let turn = p["turnId"] as? String ?? "", item = p["itemId"] as? String ?? ""
        let text: String
        let risk: SystemCommandRisk?
        var commandCheck: (String, String, String, Set<String>)?
        switch method {
        case "item/commandExecution/requestApproval":
            guard !turn.isEmpty, !item.isEmpty,
                  p["kind"] == nil || p["kind"] as? String == "command" || p["kind"] as? String == "writeStdin",
                  let command = p["command"] as? String, !command.isEmpty,
                  let commandCWD = p["cwd"] as? String, commandCWD.hasPrefix("/") else { return nil }
            risk = SystemCommandRisk.detect(command, cwd: commandCWD)
            commandCheck = (command, commandCWD, cwd, GuardPaths.current.references?.liveDirectories ?? [])
            text = command + "\n" + String(decoding: (try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        case "item/fileChange/requestApproval":
            guard !turn.isEmpty, !item.isEmpty, p["grantRoot"] == nil || p["grantRoot"] is NSNull,
                  let fileItem, fileItem["id"] as? String == item, fileItem["type"] as? String == "fileChange",
                  fileItem["status"] as? String == "inProgress",
                  let changes = fileItem["changes"] as? [JSONObject], !changes.isEmpty,
                  changes.allSatisfy({ ($0["path"] as? String)?.hasPrefix("/") == true }),
                  let data = try? JSONSerialization.data(withJSONObject: fileItem, options: [.sortedKeys]) else { return nil }
            let risks = changes.compactMap { change -> SystemCommandRisk? in
                guard let path = change["path"] as? String else { return nil }
                let kind = change["kind"] as? String ?? (change["kind"] as? JSONObject)?["type"] as? String
                if kind == "delete" { return FileDeletionCommand.pathRisk(path, cwd: cwd, literalPath: true) }
                return SystemCommandRisk.detect(tool: "Edit", input: ["file_path": path], cwd: cwd)
            }
            risk = risks.first(where: \.blocksAutomatically) ?? risks.first
            text = String(decoding: data, as: UTF8.self)
        case "mcpServer/elicitation/request":
            // Computer Use permission is an empty form with an explicit Allow
            // question. No form fields, URL or verification challenge can be
            // invented or answered through this consent-only path.
            guard CodexMCPConsent.isEmptyForm(p), let server = p["serverName"] as? String, !server.isEmpty,
                  let message = p["message"] as? String,
                  message.range(of: #"^Allow [^\r\n]+\?$"#, options: .regularExpression) != nil else { return nil }
            text = server + "\n" + message
            risk = SystemCommandRisk.detect(text, cwd: cwd)
        default: return nil
        }
        if let risk {
            // RPC ids can change when a subscriber reconnects. Command requests
            // carry a durable turn/item and can have several approval ids per item.
            let localID = p["approvalId"] as? String ?? (item.isEmpty ? rpcKey : "")
            let keys = [method, thread, turn, item, localID]
            if let data = try? JSONEncoder().encode(keys) {
                guarded(risk, PromptDetector.fingerprint(String(decoding: data, as: UTF8.self)))
            }
            if !risk.blocksAutomatically { return nil }
        }
        if method == "item/commandExecution/requestApproval",
           let decisions = p["availableDecisions"], !(decisions is NSNull),
           (decisions as? [Any])?.contains(where: { $0 as? String == "accept" }) != true { return nil }
        var denial = "decline"
        if risk != nil, let decisions = p["availableDecisions"] as? [Any], !decisions.contains(where: { $0 as? String == denial }) {
            guard decisions.contains(where: { $0 as? String == "cancel" }) else { return nil }
            denial = "cancel"
        }
        let result: JSONObject = method == "mcpServer/elicitation/request"
            ? ["action": risk == nil ? "accept" : "decline", "content": risk == nil ? [:] : NSNull(), "_meta": NSNull()]
            : ["decision": risk == nil ? "accept" : denial]
        let label = metadata["agentNickname"] as? String ?? metadata["name"] as? String ?? thread
        return Self(id: id, key: PromptDetector.fingerprint(thread + "\n" + turn + "\n" + item + "\n" + rpcKey + "\n" + String(decoding: bytes, as: UTF8.self)),
            threadID: thread, summary: "Thread: " + label + "\n" + String(text.prefix(4000)), request: String(decoding: bytes, as: UTF8.self),
            risk: risk, result: result, commandCheck: commandCheck)
    }
}

/// A tool permission and a Computer Use app prompt are separate operations.
/// Match the server from the callback, not an arbitrary substring of its text.
enum CodexMCPConsent {
    static let method = "mcpServer/elicitation/request"
    private static let computerUse: Set<String> = [
        "cua_driver", "cua-driver", "cua_repl", "cua-repl", "computer_use", "computer-use"
    ]

    static func isEmptyForm(_ params: JSONObject) -> Bool {
        guard params["mode"] as? String == "form", params["url"] == nil || params["url"] is NSNull,
              let schema = params["requestedSchema"] as? JSONObject, schema["type"] as? String == "object",
              let properties = schema["properties"] as? JSONObject, properties.isEmpty,
              schema["required"] == nil || (schema["required"] as? [String])?.isEmpty == true,
              Set(schema.keys).isSubset(of: ["type", "properties", "required", "additionalProperties"]),
              schema["additionalProperties"] == nil || schema["additionalProperties"] as? Bool == false else { return false }
        return true
    }

    static func tool(in message: String) -> (server: String, name: String)? {
        let start = "Allow the "
        guard message.hasPrefix(start), message.hasSuffix("\"?"),
              let separator = message.range(of: " MCP server to run tool \"") else { return nil }
        let server = String(message[..<separator.lowerBound].dropFirst(start.count))
        let name = String(message[separator.upperBound...].dropLast(2))
        guard !name.isEmpty, name.utf8.count <= 128,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 95 || $0 == 45 || $0 == 46 }) else { return nil }
        if server == "autoapprove" {
            guard AutoApproveMCPServer.tools.contains(where: { $0["name"] as? String == name }) else { return nil }
        } else if server == "remote-devices" {
            guard name.hasPrefix("computer_") else { return nil }
        } else if !computerUse.contains(server) { return nil }
        return (server, name)
    }

    static func isAppPrompt(_ message: String) -> Bool {
        let prefix = "Allow Computer Use to use \""
        guard message.hasPrefix(prefix), message.hasSuffix("\"?") else { return false }
        let name = message.dropFirst(prefix.count).dropLast(2)
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !name.contains("\"") &&
            !name.contains(where: \.isNewline)
    }

    static func supported(_ params: JSONObject) -> Bool {
        guard isEmptyForm(params), let server = params["serverName"] as? String,
              params["environmentId"] == nil || params["environmentId"] is NSNull || params["environmentId"] as? String == "local",
              let message = params["message"] as? String else { return false }
        let meta = params["_meta"] as? JSONObject
        guard params["_meta"] == nil || params["_meta"] is NSNull || meta != nil else { return false }
        if let tool = tool(in: message) {
            return server == tool.server &&
                (meta?["codex_approval_kind"] == nil || meta?["codex_approval_kind"] as? String == "mcp_tool_call") &&
                (meta?["tool_name"] == nil || meta?["tool_name"] as? String == tool.name)
        }
        return computerUse.contains(server) && isAppPrompt(message) &&
            meta?["codex_approval_kind"] == nil && meta?["tool_name"] == nil
    }

    static func isScreenPrompt(_ prompt: ApprovalPrompt) -> Bool {
        guard prompt.answer == "1", prompt.hasRequestBoundary, !prompt.serverVerifiedFence,
              let heading = prompt.summary.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces) else { return false }
        return tool(in: heading) != nil || isAppPrompt(heading)
    }
}

/// Only a detected, single-use Allow menu can supply this additional check.
/// Codex can display just the first few arguments of two different tool calls.
package struct AutoApproveToolPermission: Sendable {
    let server: String
    let tool: String
    let fields: [String: String]

    package init?(_ prompt: ApprovalPrompt) {
        guard prompt.answer == "1", !prompt.serverVerifiedFence, prompt.hasRequestBoundary else { return nil }
        let lines = prompt.summary.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let heading = lines.first, let permission = CodexMCPConsent.tool(in: heading) else { return nil }
        var visible: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.range(of: ": ") else { return nil }
            let key = String(line[..<separator.lowerBound]), value = String(line[separator.upperBound...])
            guard !key.isEmpty, !value.isEmpty, visible[key] == nil else { return nil }
            visible[key] = value
        }
        server = permission.server
        tool = permission.name
        fields = visible
    }

    func matches(_ item: JSONObject) -> Bool {
        guard item["type"] as? String == "mcpToolCall", item["server"] as? String == server,
              item["tool"] as? String == tool, let arguments = item["arguments"] as? JSONObject else { return false }
        return fields.allSatisfy { key, value in arguments[key] as? String == value }
    }
}

package enum CodexSubagentApprovals {
    static func activity(root: String, rows: [JSONObject], loaded: Set<String> = []) throws -> CodexActivitySnapshot {
        let owned = ownedThreads(root: root, rows: rows, includeInactive: true)
        guard let parent = owned[root] else { throw AppError.message("부모 대화의 실시간 상태를 확인하지 못했습니다.") }
        func item(_ row: JSONObject) -> CodexThreadActivity {
            let status = row["status"] as? JSONObject
            let flags = status?["activeFlags"] as? [String] ?? []
            let phase: SessionPhase
            switch status?["type"] as? String {
            case "idle": phase = .idle
            case "active": phase = flags.contains("waitingOnUserInput") ? .input : flags.contains("waitingOnApproval") ? .approval : .working
            default: phase = .unknown
            }
            let id = row["id"] as! String
            return CodexThreadActivity(id: id, title: String((taskPath(row) ?? row["agentNickname"] as? String ?? row["name"] as? String ?? id).prefix(180)), phase: phase,
                notLoaded: status?["type"] as? String == "notLoaded" ? true : nil)
        }
        var snapshot = CodexActivitySnapshot(observedAt: Date(), parent: item(parent),
            children: owned.filter { $0.key != root }.values.map(item).sorted { $0.id < $1.id })
        snapshot.liveDirectories = Set(owned.compactMap { id, row in
            guard loaded.contains(id), ["active", "idle"].contains((row["status"] as? JSONObject)?["type"] as? String ?? ""),
                  let cwd = row["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
            return cwd
        })
        return snapshot
    }

    static func taskPath(_ row: JSONObject) -> String? {
        guard let source = row["source"] as? JSONObject,
              let subagent = (source["subAgent"] ?? source["subagent"]) as? JSONObject,
              let spawn = subagent["thread_spawn"] as? JSONObject,
              let parent = row["parentThreadId"] as? String,
              spawn["parent_thread_id"] as? String == parent,
              let path = spawn["agent_path"] as? String, path.hasPrefix("/root/"),
              !path.contains("\n"), !path.contains("\r") else { return nil }
        return path
    }
    static func readActivity(target: CodexReplyTarget, cwd: String) throws -> CodexActivitySnapshot {
        let connection = try CodexQueueConnection(home: target.home, captureApprovals: true)
        let root = try connection.request("thread/read", ["threadId": target.threadID, "includeTurns": false])["thread"] as? JSONObject
        guard let root, root["id"] as? String == target.threadID, root["cwd"] as? String == cwd,
              root["parentThreadId"] == nil || root["parentThreadId"] is NSNull else {
            throw AppError.message("연결한 부모 대화가 바뀌었습니다.")
        }
        let loaded=Set(try loadedThreadIDs(connection))
        return try activity(root: target.threadID, rows: currentSubtree(connection,root:root,loaded:loaded), loaded: loaded)
    }

    /// Corroborate a fenced or scrolling approval with its loaded owner. Never
    /// respond to a server request here. The terminal retains the single delivery.
    package static func corroborateFencedApproval(target: CodexReplyTarget, cwd: String, prompt: ApprovalPrompt) throws -> FencedCodexVerification? {
        let scrolling = prompt.scrollingCodexCommand != nil
        let connection = try CodexQueueConnection(home: target.home, captureApprovals: scrolling, timeout: 4)
        let root = try connection.request("thread/read", ["threadId": target.threadID, "includeTurns": false])["thread"] as? JSONObject
        guard let root, root["id"] as? String == target.threadID,
              let rootCWD = root["cwd"] as? String,
              canonicalPath(rootCWD) == canonicalPath(cwd),
              root["parentThreadId"] == nil || root["parentThreadId"] is NSNull else {
            return nil
        }
        let loaded = Set(try loadedThreadIDs(connection))
        guard loaded.contains(target.threadID) else { return nil }
        let candidates: [(id: String, row: JSONObject)]
        if let overlay = CodexChildApprovalNavigation.request(prompt.dialog, serverVerified: true), !overlay.belongsToMain {
            let rows = try currentSubtree(connection, root: root, loaded: loaded)
            let owned = ownedThreads(root: target.threadID, rows: rows)
            candidates = owned.compactMap { id, row in
                guard id != target.threadID, loaded.contains(id), isWaitingApprovalStatus(row),
                      matchesOverlayLabel(row, label: overlay.label) else { return nil }
                return (id, row)
            }.sorted { $0.id < $1.id }
        } else {
            candidates = isWaitingApprovalStatus(root) ? [(target.threadID, root)] : []
        }
        // Ambiguous ownership (e.g. two loaded siblings sharing a label) must fail closed.
        guard candidates.count == 1, let (threadID, row) = candidates.first else { return nil }
        let turns: [JSONObject]
        if scrolling {
            // Long-lived Codex sessions can exceed the transport limit even for
            // two turns. Inspect the active turn without loading historical output.
            turns = try autoApproveTurns(threadID: threadID, permission: nil) {
                try connection.request($0, $1)
            }
        } else {
            turns = try activeTurns(connection, threadID: threadID)
        }
        let activeTurns = turns.filter { $0["status"] as? String == "inProgress" }
        guard activeTurns.count == 1, let turn = activeTurns.first,
              let turnID = turn["id"] as? String, !turnID.isEmpty else { return nil }
        let threadCWD = (row["cwd"] as? String) ?? cwd
        // Count ALL in-progress execution/tool items (including already-running commands
        // with a processId or output) so a parallel running item or stdin approval cannot
        // be hidden by filtering and confused with another item in the same turn.
        let activeExecutionItems = (turn["items"] as? [JSONObject] ?? []).filter(isActiveExecutionItem)
        if scrolling {
            // Codex can omit the pending command from turn history until it is
            // accepted. Subscribe only to this already-loaded, waiting thread
            // to see the outstanding request, just as in the child poller.
            guard turn["items"] is [JSONObject], activeExecutionItems.count <= 1,
                  activeExecutionItems.allSatisfy(isPendingApprovalItem), !Task.isCancelled,
                  let attached = try connection.request("thread/resume", ["threadId": threadID, "excludeTurns": true])["thread"] as? JSONObject,
                  attached["id"] as? String == threadID, attached["cwd"] as? String == threadCWD,
                  attached["parentThreadId"] as? String == row["parentThreadId"] as? String,
                  isWaitingApprovalStatus(attached) else { return nil }
            try connection.collectRequests()
            guard let refreshed = try connection.request("thread/read", ["threadId": threadID, "includeTurns": false])["thread"] as? JSONObject,
                  refreshed["id"] as? String == threadID, refreshed["cwd"] as? String == threadCWD,
                  isWaitingApprovalStatus(refreshed), !Task.isCancelled,
                  let latest = try connection.latestTurn(threadID: threadID, summary: refreshed),
                  latest["id"] as? String == turnID, latest["status"] as? String == "inProgress" else { return nil }
            return verifyScrollingCommand(prompt: prompt, home: target.home, threadID: threadID, turnID: turnID,
                activeItems: activeExecutionItems, requests: connection.pendingRequests, resolved: connection.resolvedRequests)
        }
        guard activeExecutionItems.count == 1, let item = activeExecutionItems.first,
              isPendingApprovalItem(item),
              let itemID = item["id"] as? String, !itemID.isEmpty,
              screenPromptMatchesServerItem(prompt: prompt, item: item, threadCWD: threadCWD) else {
            return nil
        }
        // Re-check thread status after turn read so an approval resolved between RPCs is not accepted.
        let refreshed = try connection.request("thread/read", ["threadId": threadID, "includeTurns": false])["thread"] as? JSONObject
        guard let refreshed, refreshed["id"] as? String == threadID, isWaitingApprovalStatus(refreshed) else {
            return nil
        }
        let serverCommand = item["command"] as? String
        let serverCommandCWD = (item["cwd"] as? String) ?? threadCWD
        return FencedCodexVerification(home: target.home, threadID: threadID, turnID: turnID, itemID: itemID,
            serverCommand: serverCommand, serverCommandCWD: serverCommandCWD)
    }

    package static func verifyScrollingCommand(prompt: ApprovalPrompt, home: String, threadID: String, turnID: String,
                                                activeItems: [JSONObject], requests: [JSONObject], resolved: Set<String>) -> FencedCodexVerification? {
        guard let menu = prompt.scrollingCodexCommand, case .command = CodexScreenCommand.read(prompt.dialog),
              requests.count == 1, let request = requests.first, let id = request["id"],
              let key = CodexQueueConnection.requestKey(id), !resolved.contains(key),
              request["method"] as? String == "item/commandExecution/requestApproval",
              let params = request["params"] as? JSONObject, params["kind"] as? String == "command",
              params["threadId"] as? String == threadID, params["turnId"] as? String == turnID,
              let itemID = params["itemId"] as? String, !itemID.isEmpty,
              params["environmentId"] as? String == "local",
              params["networkApprovalContext"] == nil, params["additionalPermissions"] == nil,
              let cwd = params["cwd"] as? String, cwd.hasPrefix("/"),
              let command = params["command"] as? String, !command.isEmpty,
              let decisions = params["availableDecisions"] as? [Any], decisions.count == 3,
              decisions[0] as? String == "accept", decisions[2] as? String == "cancel",
              (decisions[1] as? JSONObject)?["acceptWithExecpolicyAmendment"] is JSONObject,
              activeItems.count <= 1 else { return nil }
        if let item = activeItems.first {
            guard isPendingApprovalItem(item), item["id"] as? String == itemID,
                  item["command"] as? String == command, (item["cwd"] as? String ?? cwd) == cwd else { return nil }
        }
        let unwrapped = unwrapShellCommand(command)
        if menu.hasClippedCommand {
            // A visible prefix cannot identify the hidden tail. Require the
            // same complete shell argument in all three request fields. The
            // permanent decision is evidence only. Never select it.
            guard let unwrapped, menu.matchesReason(params["reason"] as? String),
                  let proposed = params["proposedExecpolicyAmendment"] as? [String], proposed.count == 3,
                  command.hasPrefix(proposed[0] + " " + proposed[1] + " "),
                  proposed[2].utf8.elementsEqual(unwrapped.utf8),
                  let amendment = (decisions[1] as? JSONObject)?["acceptWithExecpolicyAmendment"] as? JSONObject,
                  let arguments = amendment["execpolicy_amendment"] as? [String], arguments == proposed,
                  arguments[2].utf8.elementsEqual(unwrapped.utf8) else { return nil }
        }
        guard menu.matches(unwrapped ?? command) else { return nil }
        return FencedCodexVerification(home: home, threadID: threadID, turnID: turnID, itemID: itemID,
            serverCommand: command, serverCommandCWD: cwd)
    }

    /// A matching screen by itself is never evidence of another permission.
    /// Require the call spanning the original dispatch to have finished, then
    /// a different, uniquely pending call in that same turn on the same root.
    package static func nextAutoApproveItem(turns: [JSONObject], permission: AutoApproveToolPermission,
                                            dispatchedAt: Date, now: Date) -> String? {
        let running = turns.filter { $0["status"] as? String == "inProgress" }
        guard running.count == 1, let turn = running.first, let turnID = turn["id"] as? String, !turnID.isEmpty,
              let items = turn["items"] as? [JSONObject] else { return nil }
        let active = items.filter(isActiveExecutionItem)
        let dispatch = Int64(dispatchedAt.timeIntervalSince1970 * 1000)
        guard active.count == 1, let next = active.first, permission.matches(next),
              let nextID = next["id"] as? String, !nextID.isEmpty,
              let start = next["startedAtMs"] as? Int64, start > dispatch, start <= Int64(now.timeIntervalSince1970 * 1000),
              ["result", "error", "completedAtMs", "durationMs"].allSatisfy({ next[$0] == nil || next[$0] is NSNull }) else { return nil }
        let previous = items.filter { item in
            guard permission.matches(item), let status = item["status"] as? String,
                  status == "completed" || status == "failed",
                  let began = item["startedAtMs"] as? Int64, let ended = item["completedAtMs"] as? Int64,
                  began <= dispatch, dispatch <= ended, ended <= start else { return false }
            return true
        }
        guard previous.count == 1, let previousID = previous.first?["id"] as? String,
              !previousID.isEmpty, previousID != nextID else { return nil }
        return nextID
    }

    // Loading the full turn can exceed the queue's per-message limit. Walk
    // the active turn with deferred outputs. Missing or incomplete pages
    // cannot establish that there is only one pending tool. Only the MCP
    // repeat-delivery check needs completed calls matching its permission.
    package static func autoApproveTurns(threadID: String, permission: AutoApproveToolPermission?,
                                         request: (String, JSONObject) throws -> JSONObject) throws -> [JSONObject] {
        let response = try request("thread/turns/list", ["threadId": threadID, "limit": 2,
            "sortDirection": "desc", "itemsView": "notLoaded"])
        let active = (response["data"] as? [JSONObject] ?? []).filter { $0["status"] as? String == "inProgress" }
        guard active.count == 1, var turn = active.first, let turnID = turn["id"] as? String, !turnID.isEmpty else { return [] }
        var params: JSONObject = ["threadId": threadID, "turnId": turnID, "sortDirection": "desc", "limit": 100,
            "deferOutput": ["commandExecution": true, "mcpToolCall": true]]
        var items: [JSONObject] = [], cursors = Set<String>()
        for _ in 0..<32 {
            try Task.checkCancellation()
            let page = try request("thread/items/list", params)
            guard let entries = page["data"] as? [JSONObject], entries.count <= 100 else { return [] }
            for entry in entries {
                guard entry["turnId"] as? String == turnID, var item = entry["item"] as? JSONObject else { return [] }
                guard isActiveExecutionItem(item) || permission?.matches(item) == true else { continue }
                if item["status"] as? String != "inProgress" {
                    item.removeValue(forKey: "result")
                    item.removeValue(forKey: "error")
                }
                item["startedAtMs"] = entry["startedAtMs"]
                item["completedAtMs"] = entry["completedAtMs"]
                items.append(item)
            }
            if page["nextCursor"] == nil || page["nextCursor"] is NSNull {
                turn["items"] = items
                return [turn]
            }
            guard let cursor = page["nextCursor"] as? String, !cursor.isEmpty, cursors.insert(cursor).inserted else { return [] }
            params["cursor"] = cursor
        }
        return []
    }

    static func corroborateNextAutoApproveCall(target: CodexReplyTarget, cwd: String,
                                              permission: AutoApproveToolPermission, dispatchedAt: Date) throws -> String? {
        let connection = try CodexQueueConnection(home: target.home, timeout: 3)
        func waitingOnRoot() throws -> Bool {
            let result = try connection.request("thread/read", ["threadId": target.threadID, "includeTurns": false])
            guard let row = result["thread"] as? JSONObject, row["id"] as? String == target.threadID,
                  CodexQueueTransport.isLoadedRoot(row, cwd: cwd), isWaitingApprovalStatus(row),
                  let status = row["status"] as? JSONObject,
                  status["activeFlags"] as? [String] == ["waitingOnApproval"] else { return false }
            return true
        }
        guard try waitingOnRoot(), try loadedThreadIDs(connection).contains(target.threadID) else { return nil }
        let turns = try autoApproveTurns(threadID: target.threadID, permission: permission) {
            try connection.request($0, $1)
        }
        guard let item = nextAutoApproveItem(turns: turns, permission: permission, dispatchedAt: dispatchedAt, now: Date()),
              try waitingOnRoot() else { return nil }
        return item
    }

    private static func isWaitingApprovalStatus(_ row: JSONObject) -> Bool {
        guard let status = row["status"] as? JSONObject,
              status["type"] as? String == "active",
              (status["activeFlags"] as? [String])?.contains("waitingOnApproval") == true else { return false }
        return true
    }

    private static func isActiveExecutionItem(_ item: JSONObject) -> Bool {
        guard item["status"] as? String == "inProgress",
              let type = item["type"] as? String else { return false }
        return ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "collabAgentToolCall"].contains(type)
    }

    /// Identifies an `inProgress` command item that has not yet produced execution output
    /// or completion metadata and can correspond to an unresolved command approval prompt.
    package static func isPendingApprovalItem(_ item: JSONObject) -> Bool {
        guard item["status"] as? String == "inProgress",
              item["type"] as? String == "commandExecution" else { return false }
        func isAbsent(_ value: Any?) -> Bool { value == nil || value is NSNull }
        let output = item["aggregatedOutput"] as? String ?? ""
        let processID = item["processId"] as? String ?? ""
        return isAbsent(item["exitCode"]) && isAbsent(item["durationMs"]) && processID.isEmpty && output.isEmpty
    }

    private static func activeTurns(_ connection: CodexQueueConnection, threadID: String) throws -> [JSONObject] {
        do {
            let page = try connection.request("thread/turns/list", ["threadId": threadID, "itemsView": "full", "limit": 2, "sortDirection": "desc"], classifyError: true)
            return page["data"] as? [JSONObject] ?? []
        } catch let error as CodexControlRPCError where [-32601, -32602].contains(error.code) {
            let full = try connection.request("thread/read", ["threadId": threadID, "includeTurns": true])["thread"] as? JSONObject
            return full?["turns"] as? [JSONObject] ?? []
        } catch let error as RemoteHTTPError where error.diagnostics?["rpcCode"] == "-32601" {
            let full = try connection.request("thread/read", ["threadId": threadID, "includeTurns": true])["thread"] as? JSONObject
            return full?["turns"] as? [JSONObject] ?? []
        }
    }

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    package static func matchesOverlayLabel(_ row: JSONObject, label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("/root/") {
            return taskPath(row) == trimmed
        }
        if let name = row["name"] as? String, name == trimmed { return true }
        guard trimmed.hasSuffix("]"), let open = trimmed.lastIndex(of: "[") else { return false }
        let nick = trimmed[..<open].trimmingCharacters(in: .whitespaces)
        let role = trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)].trimmingCharacters(in: .whitespaces)
        guard !nick.isEmpty, !role.isEmpty else { return false }
        let rowNick = (row["agentNickname"] as? String ?? row["name"] as? String)?.trimmingCharacters(in: .whitespaces)
        guard rowNick == nick else { return false }
        if let rowRole = (row["agentRole"] as? String)?.trimmingCharacters(in: .whitespaces), !rowRole.isEmpty {
            return rowRole == role
        }
        if let source = row["source"] as? JSONObject,
           let subagent = (source["subAgent"] ?? source["subagent"]) as? JSONObject,
           let spawn = subagent["thread_spawn"] as? JSONObject,
           let spawnRole = (spawn["agent_role"] as? String)?.trimmingCharacters(in: .whitespaces), !spawnRole.isEmpty {
            return spawnRole == role
        }
        return false
    }

    private static func exactServerCommandLines(_ text: String) -> [String] {
        var rows = PromptDetector.normalizedLines(text)
        while rows.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { rows.removeFirst() }
        while rows.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { rows.removeLast() }
        return rows
    }

    /// Extracts raw command lines directly from the Codex command dialog without
    /// risk-parser quote rejoining, stripping only the common display margin and
    /// preserving all internal whitespace, trailing spaces and indentation verbatim.
    private static func rawScreenCommandStructure(in dialog: String) -> (groups: [[String]], omittedCounts: [Int])? {
        let rawRows = PromptDetector.normalizedLines(dialog)
        let trimmedRows = rawRows.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let menu = trimmedRows.lastIndex(where: { $0.range(of: #"^[›❯»>]\s*1\.\s+"#, options: .regularExpression) != nil }) else { return nil }
        let markers = trimmedRows[..<menu].indices.filter { trimmedRows[$0] == "$" || trimmedRows[$0].hasPrefix("$ ") }
        guard markers.count == 1, let first = markers.first else { return nil }
        let markerRaw = rawRows[first]
        let markerIndent = markerRaw.prefix { $0 == " " }.count
        let clippedRegex = try! NSRegularExpression(pattern: #"^\[(?:…|\.\.\.)\s+(\d+)\s+lines?\]$"#)

        var rawGroups: [[String]] = []
        var omittedCounts: [Int] = []
        var current: [String] = []
        let expectedMargin: Int
        if trimmedRows[first] == "$" {
            expectedMargin = markerIndent
        } else {
            let afterIndent = markerRaw.dropFirst(markerIndent)
            // After `$ `, Codex renders the command body starting at markerIndent + 2.
            let firstBody = String(afterIndent.dropFirst(2))
            current.append(firstBody)
            expectedMargin = markerIndent + 2
        }

        func stripDisplayMargin(_ row: String) -> String {
            if row.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
            let spaces = row.prefix { $0 == " " }.count
            // Strip only the fixed Codex display margin (markerIndent or markerIndent + 2),
            // never deeper user indentation inside heredocs or scripts.
            let dropCount = spaces >= expectedMargin ? expectedMargin : min(spaces, markerIndent)
            return String(row.dropFirst(dropCount))
        }

        func flushGroup() {
            var group = current
            while group.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { group.removeFirst() }
            while group.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { group.removeLast() }
            if !group.isEmpty { rawGroups.append(group) }
            current.removeAll()
        }

        for idx in (first + 1)..<menu {
            let trimmed = trimmedRows[idx]
            let ns = trimmed as NSString
            if let match = clippedRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               let count = Int(ns.substring(with: match.range(at: 1))), count > 0 {
                flushGroup()
                omittedCounts.append(count)
            } else {
                current.append(stripDisplayMargin(rawRows[idx]))
            }
        }
        flushGroup()
        guard !rawGroups.isEmpty else { return nil }
        return (rawGroups, omittedCounts)
    }

    static func unwrapShellCommand(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "/bin/zsh -lc ", "/bin/zsh -c ", "zsh -lc ", "zsh -c ",
            "/bin/bash -lc ", "/bin/bash -c ", "bash -lc ", "bash -c ",
            "/bin/sh -lc ", "/bin/sh -c ", "sh -lc ", "sh -c "
        ]
        guard let prefix = prefixes.first(where: { trimmed.hasPrefix($0) }) else { return nil }
        let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        guard body.first == "'" || body.first == "\"" else { return body }
        // Codex formats a single -lc argument as adjacent quoted spans, switching
        // delimiters around literal quotes and dollar signs. Decode just that
        // argument. Do not consume trailing words, operators or partial quotes.
        var rest = body[...], result = ""
        while let quote = rest.first {
            guard quote == "'" || quote == "\"" else { return nil }
            rest.removeFirst()
            while let ch = rest.first, ch != quote {
                rest.removeFirst()
                if quote == "\"", ch == "\\" {
                    guard let escaped = rest.first else { return nil }
                    if escaped == "\"" || escaped == "\\" || escaped == "$" || escaped == "`" {
                        rest.removeFirst()
                        result.append(escaped)
                        continue
                    }
                }
                result.append(ch)
            }
            guard !rest.isEmpty else { return nil }
            rest.removeFirst()
            // Also accept the traditional single-quote splice: 'one'\''two'.
            if quote == "'", rest.hasPrefix("\\''") {
                result.append("'")
                rest.removeFirst(2)
            }
        }
        return result
    }

    private static func matchesSingleClip(groups: [[String]], omittedCount: Int, in serverLines: [String]) -> Bool {
        guard groups.count == 2, omittedCount > 0,
              let first = groups.first, let last = groups.last,
              !first.isEmpty, !last.isEmpty,
              serverLines.count == first.count + omittedCount + last.count else { return false }
        let totalVisibleChars = groups.flatMap { $0 }.reduce(0) { $0 + $1.filter { !$0.isWhitespace }.count }
        guard totalVisibleChars >= 16 else { return false }
        return Array(serverLines.prefix(first.count)) == first && Array(serverLines.suffix(last.count)) == last
    }

    package static func screenPromptMatchesServerItem(prompt: ApprovalPrompt, item: JSONObject, threadCWD: String) -> Bool {
        let lines = PromptDetector.normalizedLines(prompt.dialog).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let heading = PromptDetector.permissionHeading(lines, agent: .codex),
              let choice = lines.firstIndex(where: { $0.range(of: #"^[›❯»>]\s*1\.\s+"#, options: .regularExpression) != nil }),
              heading.index < choice,
              let itemType = item["type"] as? String else { return false }
        // Only command executions expose the complete exact request payload for verbatim
        // server corroboration and full-command SystemCommandRisk evaluation. File edits,
        // MCP tool calls and terminal stdin prompts remain held for manual review when fenced.
        guard heading.marker == "Would you like to run the following command?",
              itemType == "commandExecution",
              let serverCommand = item["command"] as? String, !serverCommand.isEmpty,
              case .command = CodexScreenCommand.read(prompt.dialog),
              let structure = rawScreenCommandStructure(in: prompt.dialog) else {
            return false
        }
        var candidates = [exactServerCommandLines(serverCommand)]
        if let unwrapped = unwrapShellCommand(serverCommand) {
            let unwrappedLines = exactServerCommandLines(unwrapped)
            if !unwrappedLines.isEmpty { candidates.append(unwrappedLines) }
        }
        if structure.omittedCounts.isEmpty {
            guard structure.groups.count == 1, let screenLines = structure.groups.first else { return false }
            return candidates.contains(screenLines)
        }
        guard structure.omittedCounts.count == 1, let omittedCount = structure.omittedCounts.first else { return false }
        return candidates.contains { matchesSingleClip(groups: structure.groups, omittedCount: omittedCount, in: $0) }
    }
    static func children(target: CodexReplyTarget, cwd: String) throws -> [CodexSubagentRow] {
        try readActivity(target: target, cwd: cwd).children.map { CodexSubagentRow(id: $0.id, title: $0.title, status: $0.phase.title) }
    }
    /// Validate ancestry independently of server-side filtering. Missing parents,
    /// cycles, unrelated roots, forks and unloaded threads cannot acquire a policy.
    static func ownedThreads(root: String, rows: [JSONObject], includeInactive: Bool = false) -> [String: JSONObject] {
        var byID: [String: JSONObject] = [:]
        for row in rows {
            guard let id = row["id"] as? String, UUID(uuidString: id) != nil, byID[id] == nil else { return [:] }
            byID[id] = row
        }
        guard let owner = byID[root], owner["parentThreadId"] == nil || owner["parentThreadId"] is NSNull else { return [:] }
        return byID.filter { id, row in
            guard includeInactive || ["active", "idle"].contains((row["status"] as? JSONObject)?["type"] as? String ?? "") else { return false }
            var current = id, seen = Set<String>()
            while current != root {
                guard seen.insert(current).inserted, let parent = byID[current]?["parentThreadId"] as? String else { return false }
                current = parent
            }
            return true
        }
    }

    static func loadedThreads(_ connection: CodexQueueConnection) throws -> [JSONObject] {
        try loadedThreadIDs(connection).map { id in
            let response = try connection.request("thread/read", ["threadId": id, "includeTurns": false])
            guard let row = response["thread"] as? JSONObject, row["id"] as? String == id else { throw AppError.message("대화 식별자가 바뀌었습니다.") }
            return row
        }
    }

    static func loadedThreadIDs(_ connection:CodexQueueConnection)throws->[String] {
        var ids: [String] = [], cursor: String?, cursors = Set<String>()
        repeat {
            var params: JSONObject = ["limit": 100]
            if let cursor { params["cursor"] = cursor }
            let page = try connection.request("thread/loaded/list", params)
            guard let data = page["data"] as? [String], data.count <= 100,
                  data.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw AppError.message("실행 중인 대화 목록을 확인하지 못했습니다.") }
            ids += data; cursor = page["nextCursor"] as? String
            guard ids.count <= 500, Set(ids).count == ids.count,
                  cursor == nil || cursors.insert(cursor!).inserted else { throw AppError.message("실행 중인 대화 목록 한도를 초과했습니다.") }
        } while cursor != nil
        return ids
    }

    /// Read just the root and its stored descendants. The previous status path
    /// read every loaded thread one RPC at a time, which delayed updates on
    /// servers containing many unrelated conversations.
    static func subtree(_ connection:CodexQueueConnection,root:JSONObject,loaded:Set<String>? = nil,
                        didReadLive: () -> Void = {})throws->[JSONObject] {
        guard let rootID=root["id"] as? String,UUID(uuidString:rootID) != nil else{throw AppError.message("부모 대화를 확인하지 못했습니다.")}
        func legacyRows() throws -> [JSONObject] {
            didReadLive()
            let ids = try loaded ?? Set(loadedThreadIDs(connection))
            var result = [root]
            for id in ids.sorted() where id != rootID {
                try Task.checkCancellation()
                let response = try connection.request("thread/read", ["threadId": id, "includeTurns": false])
                guard let row = response["thread"] as? JSONObject, row["id"] as? String == id else {
                    throw AppError.message("대화 식별자가 바뀌었습니다.")
                }
                result.append(row)
            }
            return result
        }
        var rows=[root],ids:Set<String>=[rootID],cursor:String?,cursors=Set<String>()
        repeat {
            var params:JSONObject=["ancestorThreadId":rootID,"archived":false,"limit":100,"useStateDbOnly":true]
            if let cursor{params["cursor"]=cursor}
            let page:JSONObject
            do {page=try connection.request("thread/list",params,classifyError:true)}
            catch let error as CodexControlRPCError where [-32601,-32602].contains(error.code) {
                // Older compatible servers may not expose the experimental
                // relation filter; retain their previous complete loaded scan.
                return try legacyRows()
            }
            catch let error as RemoteHTTPError where error.diagnostics?["rpcCode"] == "-32601" {
                return try legacyRows()
            }
            guard let data=page["data"] as? [JSONObject],data.count<=100 else{throw AppError.message("서브에이전트 목록을 확인하지 못했습니다.")}
            for row in data {
                guard let id=row["id"] as? String,UUID(uuidString:id)?.uuidString.lowercased()==id,ids.insert(id).inserted,
                      let parent=row["parentThreadId"] as? String,UUID(uuidString:parent) != nil,parent != id,
                      (row["status"] as? JSONObject)?["type"] as? String != nil else {
                    throw AppError.message("서브에이전트의 부모·실행 상태를 확인하지 못했습니다.")
                }
                rows.append(row)
                guard rows.count<=4097 else{throw AppError.message("서브에이전트가 너무 많아 상태를 갱신하지 못했습니다.")}
            }
            cursor=page["nextCursor"] as? String
            guard cursor==nil || cursors.insert(cursor!).inserted else{throw AppError.message("서브에이전트 페이지 연결이 잘못되었습니다.")}
        }while cursor != nil
        return rows
    }

    /// `thread/list` with the state DB enabled is a fast source of ancestry,
    /// but its status can lag a live subagent turn. Refresh only loaded rows in
    /// this root's subtree; unrelated conversations stay out of the poll.
    static func currentSubtree(_ connection:CodexQueueConnection,root:JSONObject,loaded:Set<String>)throws->[JSONObject] {
        var liveScan = false
        let rows = try subtree(connection, root: root, loaded: loaded) { liveScan = true }
        if liveScan { return rows }
        return try rows.map { stored in
            guard let id = stored["id"] as? String, id != root["id"] as? String, loaded.contains(id) else { return stored }
            let response=try connection.request("thread/read",["threadId":id,"includeTurns":false])
            guard let live=response["thread"] as? JSONObject,live["id"] as? String==id,
                  live["cwd"] as? String==stored["cwd"] as? String,
                  live["parentThreadId"] as? String==stored["parentThreadId"] as? String else {
                throw AppError.message("서브에이전트의 최신 상태를 확인하는 동안 부모 연결이 바뀌었습니다.")
            }
            return live
        }
    }

    static func roots(target: CodexReplyTarget, cwd: String) throws -> [CodexQueueConversation] {
        let connection = try CodexQueueConnection(home: target.home, captureApprovals: true)
        return rootConversations(rows:try loadedThreads(connection),cwd:cwd)
    }
    static func rootConversations(rows:[JSONObject],cwd:String)->[CodexQueueConversation] {
        return rows.compactMap { row in
            guard row["cwd"] as? String == cwd, row["parentThreadId"] == nil || row["parentThreadId"] is NSNull,
                  let id = row["id"] as? String,
                  ["active", "idle", "systemError"].contains((row["status"] as? JSONObject)?["type"] as? String ?? "") else { return nil }
            return CodexQueueConversation(id: id, title: String((row["name"] as? String ?? row["preview"] as? String ?? id).prefix(180)))
        }
    }

    /// Attach only to loaded conversations already waiting for a decision. No
    /// new turn, policy override, model change or terminal navigation is sent.
    static func poll(target: CodexReplyTarget, cwd: String, approvalsEnabled: Bool = true,
                     guardPaths: @Sendable () async -> GuardPaths = { .current },
                     observed: @escaping @Sendable (CodexActivitySnapshot) async -> Void = { _ in },
                     guarded: @escaping @Sendable (SystemCommandRisk, String) async -> Void = { _, _ in },
                     authorize: @escaping @Sendable (CodexServerApproval) async -> Bool,
                     completed: @escaping @Sendable (CodexServerApproval, Bool) async -> Void) async throws -> (responded: Int, review: Int) {
        // Retain unsolicited requests without replying, including during a
        // read-only refresh. The guard below prevents resume/approval writes.
        let connection = try CodexQueueConnection(home: target.home, captureApprovals: true)
        let root = try connection.request("thread/read", ["threadId": target.threadID, "includeTurns": false])["thread"] as? JSONObject
        guard let root, root["id"] as? String == target.threadID, root["cwd"] as? String == cwd,
              root["parentThreadId"] == nil || root["parentThreadId"] is NSNull else { throw AppError.message("연결한 부모 대화가 바뀌었습니다. 다시 연결해주세요.") }
        let loaded=Set(try loadedThreadIDs(connection))
        let rows = try currentSubtree(connection,root:root,loaded:loaded)
        let snapshot = try activity(root: target.threadID, rows: rows, loaded: loaded)
        await observed(snapshot)
        guard approvalsEnabled else { return (0, 0) }
        let owned = ownedThreads(root: target.threadID, rows: rows)
        // Observation above remains valid when a loaded parent is stopped by
        // a provider/system error. It does not authorize approval mutations.
        guard owned[target.threadID] != nil else { return (0,0) }
        let waiting = owned.filter {
            $0.key != target.threadID && loaded.contains($0.key) && (($0.value["status"] as? JSONObject)?["activeFlags"] as? [String])?.contains("waitingOnApproval") == true
        }
        var attached: [String: JSONObject] = [:]
        for (id, metadata) in waiting {
            try Task.checkCancellation()
            let resumed = try connection.request("thread/resume", ["threadId": id, "excludeTurns": true])["thread"] as? JSONObject
            guard let resumed, resumed["id"] as? String == id, resumed["cwd"] as? String == metadata["cwd"] as? String,
                  resumed["parentThreadId"] as? String == metadata["parentThreadId"] as? String else { continue }
            attached[id] = metadata
        }
        if attached.isEmpty { return (0, 0) }
        try connection.collectRequests()
        var count = 0, review = 0, seen = Set<String>()
        // Bound this snapshot: new requests are picked up on the next poll.
        for object in connection.pendingRequests {
            try Task.checkCancellation()
            guard let id = object["id"], let rpcKey = CodexQueueConnection.requestKey(id), seen.insert(rpcKey).inserted,
                  !connection.resolvedRequests.contains(rpcKey), let params = object["params"] as? JSONObject,
                  let thread = params["threadId"] as? String, attached[thread] != nil else { continue }
            // File edits are decided by the visible, validated terminal dialog.
            // Never race that single input against a server-side approval.
            if object["method"] as? String == "item/fileChange/requestApproval" { review += 1; continue }
            var observedRisk: (SystemCommandRisk, String)?
            let paths = await guardPaths()
            let parsed = CodexServerApproval.parse(object, threads: attached, guardPaths: paths, liveDirectories: snapshot.liveDirectories) { observedRisk = ($0, $1) }
            if let (risk, key) = observedRisk { await guarded(risk, key) }
            guard let approval = parsed,
                  !connection.resolvedRequests.contains(rpcKey), await authorize(approval) else { review += 1; continue }
            do {
                try connection.respond(id: id, result: approval.result)
                // A live read acts as a round trip after the response; the
                // resolved notification is the acknowledgement, not write().
                _ = try connection.request("thread/read", ["threadId": thread, "includeTurns": false])
                try connection.collectRequests(untilResolved: rpcKey)
                await completed(approval, connection.resolvedRequests.contains(rpcKey)); count += 1
            } catch { await completed(approval, false); throw error }
        }
        return (count, review)
    }
}
