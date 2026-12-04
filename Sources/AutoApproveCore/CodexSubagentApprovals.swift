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
    public init(threadID: String, title: String, status: String = "승인 연결을 확인하고 있습니다…") {
        self.threadID = threadID; self.title = title; self.status = status
    }
}

public struct CodexSubagentRow: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let status: String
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
            guard p["mode"] as? String == "form", let server = p["serverName"] as? String, !server.isEmpty,
                  let schema = p["requestedSchema"] as? JSONObject, schema["type"] as? String == "object",
                  let properties = schema["properties"] as? JSONObject, properties.isEmpty,
                  schema["required"] == nil || (schema["required"] as? [String])?.isEmpty == true,
                  Set(schema.keys).isSubset(of: ["type", "properties", "required", "additionalProperties"]),
                  schema["additionalProperties"] == nil || schema["additionalProperties"] as? Bool == false,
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

enum CodexSubagentApprovals {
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
    static func subtree(_ connection:CodexQueueConnection,root:JSONObject)throws->[JSONObject] {
        guard let rootID=root["id"] as? String,UUID(uuidString:rootID) != nil else{throw AppError.message("부모 대화를 확인하지 못했습니다.")}
        var rows=[root],ids:Set<String>=[rootID],cursor:String?,cursors=Set<String>()
        repeat {
            var params:JSONObject=["ancestorThreadId":rootID,"archived":false,"limit":100,"useStateDbOnly":true]
            if let cursor{params["cursor"]=cursor}
            let page:JSONObject
            do {page=try connection.request("thread/list",params,classifyError:true)}
            catch let error as CodexControlRPCError where [-32601,-32602].contains(error.code) {
                // Older compatible servers may not expose the experimental
                // relation filter; retain their previous complete loaded scan.
                var legacy=try loadedThreads(connection)
                if !legacy.contains(where:{$0["id"] as? String==rootID}){legacy.append(root)}
                return legacy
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
        let rows=try subtree(connection,root:root)
        return try rows.map { stored in
            guard let id=stored["id"] as? String,loaded.contains(id) else{return stored}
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
