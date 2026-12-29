import Foundation
import Darwin
import CryptoKit

public struct CodexQueuedInput: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var attachments: Int
    package var clientMessageID: UUID? = nil
    private enum CodingKeys: String, CodingKey { case id, text, attachments }
    public init(id: String, text: String, attachments: Int = 0) {
        self.id = id; self.text = text; self.attachments = attachments
    }
}

public struct RemoteCodexQueue: Codable, Sendable {
    public var sessionID: String
    public var threadID: String
    public var items: [CodexQueuedInput]
    public var available: Bool? = nil
    public var unavailableReason: String? = nil
}
public struct CodexQueueConversation: Codable, Sendable {
    public var id: String
    public var title: String
    /// Full server name, distinct from the abbreviated picker label/preview.
    public var name: String?
    public init(id: String, title: String, name:String? = nil) { self.id = id; self.title = title;self.name=name }
}
public struct RemoteCodexConversations: Codable, Sendable {
    public var sessionID: String
    public var items: [CodexQueueConversation]
    public var available: Bool? = nil
    public var unavailableReason: String? = nil
}
public struct CodexQueueDeletion: Sendable {
    public var removed: [String]
    public var error: String?
    public init(removed: [String], error: String? = nil) { self.removed = removed; self.error = error }
}

/// The existing daemon owns this queue. Never edit its database, resume a thread,
/// start a daemon or interrupt a turn to manage pending follow-up inputs.
public struct CodexQueueTransport: Sendable {
    public static let unavailableMessage = "실행 중인 Codex의 로컬 서버를 찾지 못했습니다. Mac에서 Codex 연결을 확인해주세요."
    public static let unavailableReason = "이 Codex 실행 방식에서는 대기 입력 목록·삭제를 지원하지 않습니다. 질문 답변과 새 메시지는 같은 원본 터미널로 전달할 수 있습니다."
    public static func isAvailable(home: String) -> Bool { CodexQueueConnection.socketPath(home: home) != nil }
    public static func enqueue(_ target: CodexReplyTarget, message: String, clientMessageID: UUID = UUID()) async throws -> String {
        try await Task.detached(priority: .utility) {
            guard UUID(uuidString: target.threadID) != nil, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  message.utf8.count <= 65_536, !message.contains("\0") else {
                throw AppError.message("Codex 대화와 메시지를 다시 확인해주세요.")
            }
            let connection = try CodexQueueConnection(home: target.home)
            let clientID = clientMessageID.uuidString
            let result = try connection.request("thread/queue/add", ["threadId": target.threadID,
                "clientUserMessageId": clientID, "input": [["type": "text", "text": message]]])
            guard let submission = result["queuedSubmission"] as? JSONObject,
                  let id = submission["id"] as? String, UUID(uuidString: id) != nil,
                  let receiptID = submission["clientUserMessageId"] as? String, UUID(uuidString: receiptID) == UUID(uuidString: clientID),
                  let input = submission["input"] as? [JSONObject], input.count == 1,
                  input[0]["type"] as? String == "text", input[0]["text"] as? String == message else {
                throw AppError.message("Codex의 접수 결과를 확인하지 못했습니다. 중복 전송을 피하려면 메시지 대기열을 확인해주세요.")
            }
            return id
        }.value
    }
    package var enqueueMailbox: @Sendable (CodexReplyTarget, String, UUID) async throws -> String = { target, text, id in
        try await CodexQueueTransport.enqueue(target, message: text, clientMessageID: id)
    }
    public var list: @Sendable (CodexReplyTarget) async throws -> [CodexQueuedInput]
    public var delete: @Sendable (CodexReplyTarget, [String]) async throws -> CodexQueueDeletion
    public var conversations: @Sendable (CodexReplyTarget, String) async throws -> [CodexQueueConversation]
    public var validate: @Sendable (CodexReplyTarget, String) async throws -> Void
    // Only used when the UUID is read twice from the same live Session status
    // modal. Queue operations and name-based lookups still require their cwd.
    var validateVisibleSession: (@Sendable (CodexReplyTarget) async throws -> Void)?
    package var corroborateFencedApproval: (@Sendable (CodexReplyTarget, String, ApprovalPrompt) async throws -> FencedCodexVerification?)?
    package var nextAutoApproveCall: (@Sendable (CodexReplyTarget, String, AutoApproveToolPermission, Date) async throws -> String?)?
    package var isLiveFencedApprovalCheck: Bool = false
    public init(list: @escaping @Sendable (CodexReplyTarget) async throws -> [CodexQueuedInput],
                delete: @escaping @Sendable (CodexReplyTarget, [String]) async throws -> CodexQueueDeletion,
                conversations: @escaping @Sendable (CodexReplyTarget, String) async throws -> [CodexQueueConversation] = { _, _ in throw AppError.message("Codex 대화 목록을 지원하지 않습니다.") },
                validate: @escaping @Sendable (CodexReplyTarget, String) async throws -> Void = { _, _ in }) {
        self.list = list; self.delete = delete
        self.conversations = conversations; self.validate = validate
    }
    public static let live: CodexQueueTransport = {
        var transport = CodexQueueTransport(list: { target in
        try await Task.detached(priority: .utility) {
            let connection = try CodexQueueConnection(home: target.home)
            var result: [CodexQueuedInput] = [], cursor: String?, cursors = Set<String>(), textBudget = 200_000
            repeat {
                var params: JSONObject = ["threadId": target.threadID, "limit": 100]
                if let cursor { params["cursor"] = cursor }
                let page = try connection.request("thread/queue/list", params)
                guard let rows = page["data"] as? [JSONObject], rows.count <= 100 else {
                    throw AppError.message("Codex 대기 입력 목록을 확인하지 못했습니다.")
                }
                for row in rows {
                    guard let id = row["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
                          let input = row["input"] as? [JSONObject], input.count <= 100 else {
                        throw AppError.message("Codex 대기 입력 형식을 확인하지 못했습니다.")
                    }
                    let texts = input.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
                    let full = texts.joined(separator: "\n"), preview = String(full.prefix(min(4000,textBudget)))
                    textBudget -= preview.count
                    var item = CodexQueuedInput(id: id, text: preview + (preview.count < full.count ? "…" : ""), attachments: input.count - texts.count)
                    item.clientMessageID = (row["clientUserMessageId"] as? String).flatMap(UUID.init(uuidString:))
                    result.append(item)
                }
                cursor = page["nextCursor"] as? String
                guard result.count <= 1000, cursor == nil || cursors.insert(cursor!).inserted else {
                    throw AppError.message("Codex 대기 입력이 너무 많습니다. Mac에서 목록을 정리해주세요.")
                }
            } while cursor != nil
            return result
        }.value
    }, delete: { target, ids in
        try await Task.detached(priority: .utility) {
            let connection = try CodexQueueConnection(home: target.home)
            var removed: [String] = []
            do {
                for id in ids {
                    let result = try connection.request("thread/queue/delete", ["threadId": target.threadID, "queuedSubmissionId": id])
                    guard let deleted = result["deleted"] as? Bool else { throw AppError.message("Codex 대기 입력 삭제 결과를 확인하지 못했습니다.") }
                    if deleted { removed.append(id) }
                }
                return CodexQueueDeletion(removed: removed)
            } catch {
                return CodexQueueDeletion(removed: removed, error: error.localizedDescription)
            }
        }.value
    }, conversations: { target, cwd in
        try await Task.detached(priority: .utility) {
            let connection=try CodexQueueConnection(home:target.home)
            var cursor:String?,seen=Set<String>(),conversations:[CodexQueueConversation]=[],count=0
            repeat {
                try Task.checkCancellation()
                var params:JSONObject=["cwd":cwd,"limit":100,"useStateDbOnly":true]
                if let cursor {params["cursor"]=cursor}
                let result=try connection.request("thread/list",params)
                guard let rows=result["data"] as? [JSONObject],rows.count<=100 else {throw AppError.message("Codex 대화 목록을 읽지 못했습니다.")}
                count+=rows.count
                conversations += rows.compactMap {row in
                    guard let id=row["id"] as? String,UUID(uuidString:id) != nil,isLoadedRoot(row,cwd:cwd) else {return nil}
                    let name=row["name"] as? String
                    let title=(name ?? row["preview"] as? String ?? "Codex 대화").components(separatedBy:.newlines).first ?? "Codex 대화"
                    return CodexQueueConversation(id:id,title:String(title.prefix(180)),name:name)
                }
                guard result["nextCursor"]==nil || result["nextCursor"] is NSNull || result["nextCursor"] is String else {throw AppError.message("Codex 대화 목록의 다음 위치를 확인하지 못했습니다.")}
                cursor=result["nextCursor"] as? String
                guard count<=1000,cursor==nil || seen.insert(cursor!).inserted else {throw AppError.message("Codex 대화 목록이 너무 많거나 조회가 반복됐습니다. 대화를 직접 선택해주세요.")}
            } while cursor != nil
            return conversations
        }.value
    }, validate: { target, cwd in try await validateThread(target, expectedDirectory: cwd) })
        transport.validateVisibleSession = { target in try await validateThread(target, expectedDirectory: nil) }
        transport.corroborateFencedApproval = { target, cwd, prompt in
            let work = Task.detached(priority: .userInitiated) {
                try CodexSubagentApprovals.corroborateFencedApproval(target: target, cwd: cwd, prompt: prompt)
            }
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        }
        transport.nextAutoApproveCall = { target, cwd, permission, dispatchedAt in
            try await Task.detached(priority: .utility) {
                try CodexSubagentApprovals.corroborateNextAutoApproveCall(target: target, cwd: cwd,
                    permission: permission, dispatchedAt: dispatchedAt)
            }.value
        }
        transport.isLiveFencedApprovalCheck = true
        return transport
    }()
    private static func validateThread(_ target: CodexReplyTarget, expectedDirectory: String?) async throws {
        try await Task.detached(priority: .utility) {
            let result = try CodexQueueConnection(home: target.home).request("thread/read", ["threadId": target.threadID, "includeTurns": false])
            guard let row = result["thread"] as? JSONObject, matchesThread(row, id: target.threadID, expectedDirectory: expectedDirectory) else {
                throw RemoteHTTPError(409, "선택한 Codex 대화가 종료됐거나 폴더가 바뀌었습니다. 대화를 다시 선택해주세요.")
            }
        }.value
    }
    package static func matchesThread(_ row: JSONObject, id: String, expectedDirectory: String?) -> Bool {
        guard row["id"] as? String == id, let path = row["cwd"] as? String else { return false }
        if let expectedDirectory { return isLoadedRoot(row, cwd: expectedDirectory) }
        return UUID(uuidString: id) != nil && TerminalProfileEntry.path(path) && hasLoadedRootStatus(row)
    }
    static func isLoadedRoot(_ row: JSONObject, cwd: String) -> Bool {
        guard let path = row["cwd"] as? String, hasLoadedRootStatus(row) else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
    }
    private static func hasLoadedRootStatus(_ row: JSONObject) -> Bool {
        guard let status = (row["status"] as? JSONObject)?["type"] as? String, ["active", "idle", "systemError"].contains(status), row["source"] is String,
              row["parentThreadId"] == nil || row["parentThreadId"] is NSNull else { return false }
        return true
    }
}

/// Codex's user-owned Unix control socket carries RFC 6455 WebSocket JSON-RPC.
/// All blocking I/O runs off the main actor and is bounded by one deadline.
final class CodexQueueConnection {
    private var fd: Int32 = -1
    private var buffered = Data()
    private var deadline = Date().addingTimeInterval(8)
    private var sequence = 0
    private(set) var initializedAgent: String?
    private(set) var initializedHome: String?
    private let captureApprovals: Bool
    private let requestScopedDeadline:Bool
    var pendingRequests: [JSONObject] = []
    var resolvedRequests = Set<String>()
    static func socketPath(home: String) -> String? {
        let entry = URL(fileURLWithPath: home).appendingPathComponent("app-server-control/app-server-control.sock")
        var link = stat()
        guard lstat(entry.path, &link) == 0, link.st_uid == getuid(),
              (link.st_mode & S_IFMT) == S_IFSOCK || (link.st_mode & S_IFMT) == S_IFLNK else {
            return nil
        }
        // Codex publishes a user-owned link to its socket in a private temporary directory.
        let path = entry.resolvingSymlinksInPath().path
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK else {
            return nil
        }
        return path
    }
    init(home: String, captureApprovals: Bool = false,requestScopedDeadline:Bool=false, timeout:TimeInterval=8) throws {
        self.captureApprovals = captureApprovals
        self.requestScopedDeadline=captureApprovals || requestScopedDeadline
        deadline = Date().addingTimeInterval(timeout)
        guard let path = Self.socketPath(home: home) else {
            throw RemoteHTTPError(409, CodexQueueTransport.unavailableMessage, diagnostics: ["delivery": "not_started"])
        }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw AppError.message("Codex 서버 경로가 너무 깁니다.") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AppError.message("Codex 서버 연결을 만들지 못했습니다.") }
        do {
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw AppError.message("Codex 서버 연결을 설정하지 못했습니다.") }
            let status = withUnsafePointer(to: &address) { pointer in pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            } }
            if status != 0 {
                guard errno == EINPROGRESS else { throw CodexControlConnectionError("Codex 서버에 연결하지 못했습니다.") }
                try wait(POLLOUT)
                var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw CodexControlConnectionError("Codex 서버에 연결하지 못했습니다.") }
            }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw AppError.message("Codex 서버의 사용자를 확인하지 못했습니다.") }
            let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            try write(Data("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8))
            var head = Data()
            let terminator = Data([13, 10, 13, 10])
            while true {
                let searchStart = max(0, head.count - 3)
                let remaining = 16_384 - head.count
                guard remaining > 0 else { throw AppError.message("Codex 서버 응답이 너무 큽니다.") }
                head.append(try readChunk(maximum: min(4096, remaining)))
                if let delimiter = head.range(of: terminator, in: searchStart..<head.endIndex) {
                    buffered = Data(head[delimiter.upperBound...])
                    head.removeSubrange(delimiter.upperBound..<head.endIndex)
                    break
                }
            }
            let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") { headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
            }
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            guard lines.first?.split(separator: " ").dropFirst().first == "101", headers["upgrade"]?.lowercased() == "websocket",
                  headers["sec-websocket-accept"] == accept else { throw AppError.message("Codex 대기열 서버의 연결 형식을 지원하지 않습니다.") }
            let initialized = try request("initialize", ["clientInfo": ["name": "autoapprove", "version": RemoteWebVersion.current?.version ?? "0.2.72"], "capabilities": ["experimentalApi": true]])
            initializedAgent = initialized["userAgent"] as? String
            initializedHome = initialized["codexHome"] as? String
            try send(["method": "initialized"])
        } catch {
            Darwin.close(fd); fd = -1
            // Initialization has not submitted any queue operation.
            throw RemoteHTTPError(409, error.localizedDescription, diagnostics: ["delivery": "not_started"])
        }
    }
    deinit { if fd >= 0 { Darwin.close(fd) } }
    func nativePeerIdentity() throws -> CodexNativeKernelPeer {
        try .connectedSocket(fd)
    }

    func peerProcessID() throws -> Int32 {
        var pid:Int32=0,size=socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&pid,&size)==0,size==socklen_t(MemoryLayout<Int32>.size),pid>0 else {throw AppError.message("현재 Codex 서버의 프로세스 연결을 확인하지 못했습니다.")}
        return pid
    }
    func request(_ method: String, _ params: JSONObject, classifyError: Bool = false) throws -> JSONObject {
        if requestScopedDeadline { deadline = Date().addingTimeInterval(8) }
        sequence += 1; let id = sequence
        try send(["id": id, "method": method, "params": params])
        while true {
            guard let object = try JSONSerialization.jsonObject(with: message()) as? JSONObject else { throw AppError.message("Codex 응답을 읽지 못했습니다.") }
            if let incoming = object["id"], object["method"] != nil {
                if captureApprovals { pendingRequests.append(object); continue }
                // Requests are shared across clients. Even an error consumes the
                // server callback and can strand the original TUI approval.
                // Observers must leave the request to its owning approval client.
                _ = incoming
                continue
            }
            if object["method"] as? String == "serverRequest/resolved", let params = object["params"] as? JSONObject, let requestID = params["requestId"], let key = Self.requestKey(requestID) { resolvedRequests.insert(key) }
            guard object["id"] as? Int == id else { continue }
            if let error = object["error"] as? JSONObject {
                if error["code"] as? Int == -32601 { throw RemoteHTTPError(409,"이 Codex 버전은 요청한 제어 기능을 지원하지 않습니다. Codex를 업데이트해주세요.",diagnostics:["delivery":"not_started","rpcCode":"-32601"]) }
                let failure = CodexControlRPCError(method: method, code: error["code"] as? Int ?? 0, reason: error["message"] as? String ?? "")
                if classifyError { throw failure }
                throw RemoteHTTPError(409, failure.localizedDescription, diagnostics: ["delivery": "not_started"])
            }
            guard let result = object["result"] as? JSONObject else { throw AppError.message("Codex 제어 응답을 확인하지 못했습니다.") }
            return result
        }
    }
    /// Only repeat this metadata read. An interrupt, resume or other write must
    /// never be replayed just because history was temporarily unavailable.
    func latestTurn(threadID: String, summary: JSONObject, allowUnmaterializedIdle: Bool = false) throws -> JSONObject? {
        func read() throws -> JSONObject? {
            let page = try request("thread/turns/list", [
                "threadId": threadID, "limit": 1, "itemsView": "notLoaded", "sortDirection": "desc"
            ], classifyError: true)
            guard let rows = page["data"] as? [JSONObject], rows.count <= 1 else {
                throw AppError.message("최근 작업 기록을 확인하지 못했습니다.")
            }
            return rows.first
        }
        do {
            return try read()
        } catch let error as CodexControlRPCError where error.isTurnHistoryRejection {
            guard !error.isEphemeralHistory, summary["ephemeral"] as? Bool != true,
                  !error.isFirstMessageRejection || error.isUnmaterialized(threadID),
                  summary["id"] as? String == threadID,
                  let state = (summary["status"] as? JSONObject)?["type"] as? String,
                  ["idle", "active", "systemError", "notLoaded"].contains(state) else { throw error }
            try Task.checkCancellation()
            let response = try request("thread/read", ["threadId": threadID, "includeTurns": false])
            let fields: Set<String> = ["id", "status", "ephemeral", "threadSource", "parentThreadId", "source",
                                       "cwd", "path", "modelProvider", "canAcceptDirectInput"]
            guard let fresh = response["thread"] as? JSONObject,
                  NSDictionary(dictionary: summary.filter { fields.contains($0.key) })
                    .isEqual(to: fresh.filter { fields.contains($0.key) }) else {
                throw AppError.message("기록을 확인하는 동안 대화나 실행 상태가 바뀌었습니다. 현재 작업을 확인한 뒤 다시 시도해주세요.")
            }
            // Only the exact first-message rejection for this twice-idle
            // conversation can stand in for an empty history.
            if allowUnmaterializedIdle && state == "idle" && error.isUnmaterialized(threadID) { return nil }
            try Task.checkCancellation()
            guard let turn = try read(), let id = turn["id"] as? String, !id.isEmpty, id.utf8.count <= 256 else { throw error }
            return turn
        }
    }
    private func send(_ object: JSONObject) throws { try frame(1, JSONSerialization.data(withJSONObject: object)) }
    private func frame(_ opcode: UInt8, _ payload: Data) throws {
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        var data = Data([0x80 | opcode])
        if payload.count < 126 { data.append(0x80 | UInt8(payload.count)) }
        else if payload.count <= 65_535 { data.append(0x80 | 126); data.append(UInt8(payload.count >> 8)); data.append(UInt8(payload.count & 255)) }
        else if payload.count <= 256_000 {
            data.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8((UInt64(payload.count) >> shift) & 255)) }
        } else { throw AppError.message("Codex 대기열 요청이 너무 큽니다.") }
        data.append(contentsOf: mask); data.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        try write(data)
    }
    private func message(returnAfterControl: Bool = false) throws -> Data {
        var result = Data(), started = false
        while true {
            let header = Array(try read(2)), opcode = header[0] & 15, final = header[0] & 0x80 != 0
            guard header[0] & 0x70 == 0, header[1] & 0x80 == 0 else { throw AppError.message("Codex 서버 프레임 형식이 올바르지 않습니다.") }
            var size = UInt64(header[1] & 127)
            if size == 126 { size = try read(2).reduce(0) { $0 << 8 | UInt64($1) } }
            else if size == 127 { size = try read(8).reduce(0) { $0 << 8 | UInt64($1) } }
            guard size <= 2_000_000, result.count + Int(size) <= 2_000_000 else { throw AppError.message("Codex 대기열 응답이 너무 큽니다.") }
            let payload = try read(Int(size))
            if opcode >= 8 {
                guard final, size <= 125 else { throw AppError.message("Codex 서버 제어 프레임이 올바르지 않습니다.") }
                if opcode == 9 || opcode == 10 {
                    if opcode == 9 { try frame(10, payload) }
                    if returnAfterControl && !started { return Data() }
                    continue
                }
                throw CodexControlConnectionError("Codex 서버 연결이 끝났습니다. 목록을 다시 확인해주세요.")
            }
            guard opcode == 1 && !started || opcode == 0 && started else { throw AppError.message("Codex 응답 프레임을 읽지 못했습니다.") }
            started = true; result.append(payload)
            if final { return result }
        }
    }
    private func wait(_ events: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, !Task.isCancelled else { throw CodexControlConnectionError("Codex 대기열 응답 시간이 초과되었습니다. 목록을 다시 확인해주세요.") }
            let sliceMs = Int32(ceil(min(remaining, 0.25) * 1000))
            let status = Darwin.poll(&descriptor, 1, max(1, sliceMs))
            if status < 0 && errno == EINTR { continue }
            if status == 0 { continue }
            guard status > 0, descriptor.revents & Int16(events) != 0 else { throw CodexControlConnectionError("Codex 서버 응답을 받지 못했습니다. 목록을 다시 확인해주세요.") }
            return
        }
    }
    private func readChunk(maximum: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: maximum)
        while true {
            try wait(POLLIN)
            let size = Darwin.recv(fd, &bytes, bytes.count, 0)
            if size < 0 && [EINTR, EAGAIN].contains(errno) { continue }
            guard size > 0 else { throw CodexControlConnectionError("Codex 서버 연결이 끝났습니다.") }
            return Data(bytes.prefix(size))
        }
    }

    private func read(_ count: Int) throws -> Data {
        let prefix = min(count, buffered.count)
        var result = Data(buffered.prefix(prefix))
        buffered.removeFirst(prefix)
        while result.count < count {
            result.append(try readChunk(maximum: min(65_536, count - result.count)))
        }
        return result
    }

    /// Transfer this dedicated, initialized connection to one serial reader.
    /// It never resumes a thread or responds to a shared server request.
    func statusStream() -> AsyncStream<CodexStatusEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(128)) { continuation in
            let queue = DispatchQueue(label: "AutoApprove.codex.status", qos: .userInitiated)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let read: @Sendable () -> Void = { [self] in
                guard !source.isCancelled else { return }
                // A queued readiness callback may already have been drained
                // by the initial read of buffered handshake data.
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if buffered.isEmpty && Darwin.poll(&descriptor, 1, 0) == 0 { return }
                do {
                    repeat {
                        // A quiet server is normal. Only a partial frame has a deadline.
                        deadline = Date().addingTimeInterval(2)
                        let data = try message(returnAfterControl: true)
                        if !data.isEmpty, let event = CodexStatusEvent.decode(data) {
                            if case .terminated = continuation.yield(event) { return }
                        }
                    } while !buffered.isEmpty && !source.isCancelled
                } catch {
                    continuation.finish()
                }
            }
            source.setEventHandler(handler: read)
            // Keep the descriptor alive through the cancel handler, even if the
            // caller cancels while a WebSocket frame is being read.
            source.setCancelHandler { [self] in withExtendedLifetime(self) {} }
            continuation.onTermination = { _ in source.cancel() }
            if !buffered.isEmpty { queue.async(execute: read) }
            source.resume()
        }
    }
    static func requestKey(_ id: Any) -> String? {
        if let value=id as? String { return "s:"+value }
        if let value=id as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return "n:"+value.stringValue }
        return nil
    }
    func collectRequests(untilResolved key: String? = nil) throws {
        deadline=Date().addingTimeInterval(2)
        for _ in 0..<256 {
            if let key,resolvedRequests.contains(key) { return }
            var descriptor=pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            guard !buffered.isEmpty || Darwin.poll(&descriptor,1,150)>0 else { return }
            let object=try JSONSerialization.jsonObject(with:message()) as? JSONObject ?? [:]
            if object["id"] != nil,object["method"] != nil { pendingRequests.append(object) }
            if object["method"] as? String == "serverRequest/resolved",let params=object["params"] as? JSONObject,let id=params["requestId"],let rpcKey=Self.requestKey(id) { resolvedRequests.insert(rpcKey) }
        }
    }
    func respond(id:Any,result:JSONObject) throws { deadline=Date().addingTimeInterval(8);try send(["id":id,"result":result]) }
    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(POLLOUT)
                let size = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if size < 0 && [EINTR, EAGAIN].contains(errno) { continue }
                guard size > 0 else { throw AppError.message("Codex 대기열 요청을 보내지 못했습니다.") }
                offset += size
            }
        }
    }
}

struct CodexControlConnectionError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

package struct CodexControlRPCError: LocalizedError {
    package init(method: String, code: Int, reason: String) {
        self.method = method; self.code = code; self.reason = reason
    }
    let method: String
    let code: Int
    let reason: String
    package var errorDescription: String? {
        if isTurnHistoryRejection {
            if isEphemeralHistory {
                return "기록을 조회할 수 없는 임시 대화가 열려 있습니다. 임시 작업이 끝난 뒤 다시 시도해주세요. (-32600)"
            }
            if isFirstMessageRejection {
                return "Codex가 첫 메시지의 기록을 아직 만들지 않았습니다. 대화가 준비된 뒤 다시 시도해주세요. (-32600)"
            }
            return "Codex에서 최근 작업 기록을 확인하지 못했습니다. 대화가 준비된 뒤 다시 시도해주세요. (-32600)"
        }
        return "Codex 제어 요청 \(method)이 거절되었습니다. 현재 대화 상태를 다시 확인해주세요. (\(code))"
    }
    var isTurnHistoryRejection: Bool { method == "thread/turns/list" && code == -32600 }
    var isEphemeralHistory: Bool {
        isTurnHistoryRejection && reason == "ephemeral threads do not support thread/turns/list"
    }
    private static let firstMessageSuffix = " is not materialized yet; thread/turns/list is unavailable before first user message"
    var isFirstMessageRejection: Bool {
        isTurnHistoryRejection && reason.hasSuffix(Self.firstMessageSuffix)
    }
    func isUnmaterialized(_ threadID: String) -> Bool {
        isFirstMessageRejection && reason == "thread \(threadID)" + Self.firstMessageSuffix
    }
}
