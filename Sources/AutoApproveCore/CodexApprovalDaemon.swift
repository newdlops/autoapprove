import Foundation
import Darwin

/// One job addresses one original Terminal process and one root. The saved
/// directory is a hint. Reconfirm both ends of the live connection before use.
struct CodexDaemonTarget: Codable, Equatable, Sendable {
    let session: String
    let pid: Int32
    let tty: String
    let home: String
    let thread: String
    let cwd: String
    let title: String?
    let bound: Bool

    func matchesProcess(peer: Int32? = nil) -> Bool {
        guard let record = try? ProcessDiscovery.read(pid: pid).first(where: { $0.pid == pid }),
              record.key == session, record.agent == .codex, record.isForeground,
              "/dev/" + record.tty == tty else { return false }
        return CodexServerLocation.connectedHome(pid: pid, hints: [home], peerPID: peer) == home
    }

    func matchesRoot(_ row: JSONObject, loaded: [String]) -> Bool {
        guard CodexQueueTransport.matchesThread(row, id: thread, expectedDirectory: cwd),
              loaded.contains(thread), CodexDaemonRequest.waiting(row, thread: thread, cwd: cwd) else { return false }
        if bound { return true }
        guard let title, let name = row["name"] as? String, let id = UUID(uuidString: thread),
              CodexGroupNamedConversation.labels(title: title, cwd: cwd).contains(CodexGroupNamedConversation.rendered(name)) else { return false }
        return CodexGroupNamedConversation.lookup(title: title, cwd: cwd, home: home, resumed: id, loadedIDs: { loaded }) == thread
    }
}

package enum CodexDaemonRequest {
    package static func waiting(_ row: JSONObject, thread: String, cwd: String) -> Bool {
        guard row["id"] as? String == thread, row["cwd"] as? String == cwd,
              row["parentThreadId"] == nil || row["parentThreadId"] is NSNull,
              let status = row["status"] as? JSONObject, status["type"] as? String == "active",
              let flags = status["activeFlags"] as? [String] else { return false }
        return flags.contains("waitingOnApproval")
    }

    /// No shell input, permission expansion, file changes, ordinary questions
    /// or permanent decisions. Unsupported requests retain their existing path.
    package static func eligible(_ object: JSONObject, thread: String) -> Bool {
        guard let request = object["id"], CodexQueueConnection.requestKey(request) != nil,
              (request as? String)?.isEmpty != true,
              let params = object["params"] as? JSONObject, params["threadId"] as? String == thread else { return false }
        switch object["method"] as? String {
        case "item/commandExecution/requestApproval":
            guard let turn = params["turnId"] as? String, !turn.isEmpty,
                  let item = params["itemId"] as? String, !item.isEmpty,
                  params["kind"] == nil || params["kind"] as? String == "command",
                  params["environmentId"] == nil || params["environmentId"] as? String == "local",
                  params["additionalPermissions"] == nil || params["additionalPermissions"] is NSNull,
                  params["networkApprovalContext"] == nil || params["networkApprovalContext"] is NSNull,
                  let command = params["command"] as? String, !command.isEmpty,
                  let cwd = params["cwd"] as? String, TerminalProfileEntry.path(cwd) else { return false }
            if let choices = params["availableDecisions"], !(choices is NSNull) {
                return (choices as? [Any])?.contains { $0 as? String == "accept" } == true
            }
            return true
        case CodexMCPConsent.method:
            // An MCP-initiated app permission may have no associated turn.
            // The verified waiting root and original RPC ID are still mandatory.
            guard params["turnId"] == nil || params["turnId"] is NSNull ||
                  (params["turnId"] as? String)?.isEmpty == false else { return false }
            return CodexMCPConsent.supported(params)
        default: return false
        }
    }

    package static func nextRequest(_ pending: [JSONObject], thread: String, resolved: Set<String>) -> JSONObject? {
        var seen = Set<String>()
        let requests = pending.filter { item in
            guard let id = item["id"], let key = CodexQueueConnection.requestKey(id),
                  let params = item["params"] as? JSONObject, params["threadId"] as? String == thread,
                  !resolved.contains(key) else { return false }
            return seen.insert(key).inserted
        }
        // A batch may contain parallel tool calls and human questions. Respond
        // to just one exact callback, then re-read the live state for the next.
        return requests.first {
            (requests.count == 1 || $0["method"] as? String == CodexMCPConsent.method) && eligible($0, thread: thread)
        }
    }

    static func run(_ target: CodexDaemonTarget, authorize: (JSONObject) -> JSONObject?) throws -> String {
        guard target.matchesProcess() else { return "unavailable" }
        let connection = try CodexQueueConnection(home: target.home, captureApprovals: true, timeout: 3)
        let peer = try connection.peerProcessID()
        guard target.matchesProcess(peer: peer) else { return "unavailable" }
        func read() throws -> JSONObject {
            try connection.request("thread/read", ["threadId": target.thread, "includeTurns": false])["thread"] as? JSONObject ?? [:]
        }
        let root = try read()
        guard waiting(root, thread: target.thread, cwd: target.cwd) else { return "idle" }
        let loaded = try CodexSubagentApprovals.loadedThreadIDs(connection)
        guard target.matchesRoot(root, loaded: loaded) else { return "unavailable" }
        // Only attach to an already-loaded, waiting root. No turn is created,
        // no model or policy overrides are supplied, and no history is fetched.
        guard let attached = try connection.request("thread/resume", ["threadId": target.thread, "excludeTurns": true])["thread"] as? JSONObject,
              waiting(attached, thread: target.thread, cwd: target.cwd) else { return "idle" }
        if connection.pendingRequests.isEmpty { try connection.collectRequests() }
        let fresh = try read()
        guard waiting(fresh, thread: target.thread, cwd: target.cwd) else { return "idle" }
        guard let request = nextRequest(connection.pendingRequests, thread: target.thread, resolved: connection.resolvedRequests),
              let id = request["id"],
              let key = CodexQueueConnection.requestKey(id),
              let data = try? JSONSerialization.data(withJSONObject: request), data.count < 1_000_000 else { return "screen" }
        guard target.matchesProcess(peer: peer), let result = authorize(request) else { return "held" }
        // Recheck the original callback after the asynchronous policy decision.
        // A concurrent manual answer is final, including while another item waits.
        guard target.matchesProcess(peer: peer), try waiting(read(), thread: target.thread, cwd: target.cwd),
              !connection.resolvedRequests.contains(key) else { return "superseded" }
        try connection.respond(id: id, result: result)
        _ = try read()
        try connection.collectRequests(untilResolved: key)
        return connection.resolvedRequests.contains(key) ? "confirmed" : "unknown"
    }
}

/// The app owns the only endpoint of this subprocess's inherited socket.
/// There is no filesystem listener, login item or standalone grant interface.
package final class CodexApprovalDaemon: @unchecked Sendable {
    private final class Decision {
        let ready = DispatchSemaphore(value: 0)
        var result: JSONObject?
    }
    private let socket: SocketConnection
    private let lock = NSLock()
    private var jobs: [String: Decision] = [:]

    init(_ socket: SocketConnection) { self.socket = socket }

    package static func run() async throws {
        let parent = getppid()
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard parent > 1, proc_pidpath(parent, &path, UInt32(path.count)) > 0,
              let end = path.firstIndex(of: 0), let own = Bundle.main.executableURL else { throw CancellationError() }
        let executable = URL(fileURLWithPath: String(decoding: path[..<end], as: UTF8.self))
        guard ["AutoApproveApp", "autoapprove"].contains(executable.lastPathComponent),
              executable.deletingLastPathComponent().resolvingSymlinksInPath().path == own.deletingLastPathComponent().resolvingSymlinksInPath().path,
              getppid() == parent else { throw CancellationError() }
        let socket = SocketConnection(fd: STDIN_FILENO, timeout: 2)
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(STDIN_FILENO, &uid, &gid) == 0, uid == getuid() else { throw CancellationError() }
        let worker = CodexApprovalDaemon(socket)
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                             reason: "Monitor active Codex approvals")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let queue = DispatchQueue(label: "AutoApprove.approval.daemon", qos: .userInitiated)
        // Drive recovery from the helper even when no discovery pass or
        // window update is scheduled by the GUI.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { if !socket.send(["op": "tick"]) { socket.close() } }
        timer.resume()
        defer { timer.cancel() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            socket.startReceiving(on: queue,
                                  handler: { packet, _ in worker.receive(packet) }, disconnected: { _ in done.resume() })
        }
    }

    func receive(_ packet: JSONObject) {
        guard let token = packet["token"] as? String, UUID(uuidString: token) != nil else { return }
        if packet["op"] as? String == "decision" {
            lock.withLock {
                guard let job = jobs[token] else { return }
                job.result = packet["result"] as? JSONObject
                job.ready.signal()
            }
            return
        }
        guard packet["op"] as? String == "check", let raw = packet["target"] as? JSONObject,
              let bytes = try? JSONSerialization.data(withJSONObject: raw),
              let target = try? JSONDecoder().decode(CodexDaemonTarget.self, from: bytes) else { return }
        let job = Decision()
        guard lock.withLock({ () -> Bool in
            guard jobs[token] == nil, jobs.count < 64 else { return false }
            jobs[token] = job
            return true
        }) else { socket.send(["token": token, "state": "busy"]); return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let state = try? CodexDaemonRequest.run(target) { request in
                let deadline = DispatchTime.now() + 3
                guard socket.send(["token": token, "request": request, "expires": ProcessInfo.processInfo.systemUptime + 3]),
                      job.ready.wait(timeout: deadline) == .success else { return nil }
                return lock.withLock { job.result }
            }
            _ = lock.withLock { jobs.removeValue(forKey: token) }
            socket.send(["token": token, "state": state ?? "unavailable"])
        }
    }
}
