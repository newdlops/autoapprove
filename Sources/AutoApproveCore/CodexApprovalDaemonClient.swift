import Darwin
import Foundation

/// The GUI grants a single response to a live callback. No pending operation
/// is replayed when the helper restarts. All routing and grants are per tab.
@MainActor final class CodexApprovalDaemonClient {
    private final class Job {
        let target: CodexDaemonTarget
        let token = UUID().uuidString
        var expires: TimeInterval?
        var reservation: (AgentSession, CodexServerApproval)?
        var mcp = false
        var followUp = false
        var waitingScreen = false
        init(_ target: CodexDaemonTarget) { self.target = target }
    }

    private weak var engine: ApprovalEngine?
    private var process: Process?
    private var socket: SocketConnection?
    private let channel = DispatchQueue(label: "AutoApprove.approval.channel", qos: .userInitiated)
    private var targets: [String: CodexDaemonTarget] = [:]
    private var jobs: [String: Job] = [:]
    private var nextCheck: [String: TimeInterval] = [:]
    private var held = Set<String>()
    private var useScreen = Set<String>()
    private var answered = Set<String>()
    private var launchAfter: TimeInterval = 0
    private var counters: [String: Int] = [:]

    var diagnostics: JSONObject {
        var data: JSONObject = counters
        data["running"] = process?.isRunning == true
        data["pid"] = process?.processIdentifier ?? 0
        data["targets"] = targets.count
        data["inFlight"] = jobs.count
        return data
    }

    private func start() throws {
        guard let executable = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("autoapprove"),
              FileManager.default.isExecutableFile(atPath: executable.path) else { throw CancellationError() }
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw CancellationError() }
        let local = SocketConnection(fd: pair[0], timeout: 2)
        let remote = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { try? remote.close() }
        let worker = Process()
        worker.executableURL = executable
        worker.arguments = ["codex-approval-daemon"]
        worker.standardInput = remote
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        worker.qualityOfService = .userInitiated
        try worker.run()
        socket = local
        process = worker
        counters["launches", default: 0] += 1
        local.startReceiving(on: channel, handler: { [weak self] packet, link in
            Task { @MainActor [weak self] in
                guard let self, self.socket === link else { return }
                await self.receive(packet)
            }
        }, disconnected: { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self, self.socket?.id == id else { return }
                self.counters["disconnects", default: 0] += 1
                self.stop()
            }
        })
    }

    private func send(_ packet: JSONObject) {
        guard let socket else { return }
        channel.async { if !socket.send(packet) { socket.close() } }
    }

    private func stop() {
        socket?.close()
        socket = nil
        process = nil
        for job in Array(jobs.values) { finish(job, state: "unavailable") }
        nextCheck.removeAll()
        held.removeAll()
    }

    func update(_ candidates: [CodexDaemonTarget], engine: ApprovalEngine) {
        self.engine = engine
        let unique = Dictionary(grouping: candidates, by: \.thread).values.compactMap { $0.count == 1 ? $0.first : nil }
        let incoming = Dictionary(uniqueKeysWithValues: unique.map { ($0.session, $0) })
        let previous = targets
        targets = incoming
        for (id, target) in previous where incoming[id] != target {
            nextCheck.removeValue(forKey: id)
            held.remove(id)
            answered.remove(id)
            useScreen.remove(id)
            if let job = jobs[id] { finish(job, state: "retired") }
        }
        guard !targets.isEmpty else { stop(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if socket == nil, now >= launchAfter {
            launchAfter = now + 4
            do { try start() } catch { counters["launchFailures", default: 0] += 1 }
        }
        recover()
    }

    private func recover() {
        guard socket != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Also recover waits already present at startup or missed during reconnect.
        for id in targets.keys where now >= nextCheck[id, default: 0] { check(id) }
    }

    func wake(_ id: String, thread: UUID) {
        guard targets[id]?.thread == thread.uuidString.lowercased() else { return }
        useScreen.remove(id)
        held.remove(id)
        if let job = jobs[id] { job.followUp = true }
        else { check(id) }
    }

    /// Hold only this tab while its command callback is being inspected. An
    /// old painted approval must never cause a second input after a response.
    func deferScreen(_ id: String) -> Bool {
        guard targets[id] != nil else { return false }
        if let job = jobs[id] { job.waitingScreen = true; return true }
        if answered.contains(id) || held.contains(id) { return true }
        guard socket != nil, !useScreen.contains(id) else { return false }
        check(id)
        jobs[id]?.waitingScreen = true
        return jobs[id] != nil
    }

    func clearedScreen(_ id: String) {
        guard jobs[id]?.reservation == nil else { return }
        answered.remove(id)
        useScreen.remove(id)
    }

    private func check(_ id: String) {
        guard socket != nil, jobs[id] == nil, let target = targets[id],
              let data = try? JSONEncoder().encode(target),
              let object = try? JSONSerialization.jsonObject(with: data) as? JSONObject else { return }
        let job = Job(target)
        jobs[id] = job
        job.waitingScreen = engine?.cancelCodexScreenReservation(id) == true
        send(["op": "check", "target": object, "token": job.token])
        Task { [weak self, weak job] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, let job, self.jobs[id] === job else { return }
            self.finish(job, state: "timeout")
        }
    }

    func current(_ target: CodexDaemonTarget, token: String) -> Bool {
        guard targets[target.session] == target, let job = jobs[target.session], job.token == token,
              let expires = job.expires, socket != nil else { return false }
        return ProcessInfo.processInfo.systemUptime + 0.15 < expires
    }

    private func receive(_ packet: JSONObject) async {
        if packet["op"] as? String == "tick" { recover(); return }
        guard let token = packet["token"] as? String,
              let job = jobs.values.first(where: { $0.token == token }) else { return }
        let id = job.target.session
        if let state = packet["state"] as? String {
            finish(job, state: state)
            return
        }
        guard let request = packet["request"] as? JSONObject, job.expires == nil,
              let expires = packet["expires"] as? TimeInterval, let engine else { return }
        job.expires = expires
        job.mcp = request["method"] as? String == CodexMCPConsent.method
        counters["requests", default: 0] += 1
        var reply: JSONObject = ["op": "decision", "token": token]
        if let reservation = await engine.authorizeCodexDaemon(job.target, request: request, token: token) {
            job.reservation = reservation
            answered.insert(id)
            reply["result"] = reservation.1.result
        }
        if jobs[id] === job { send(reply) }
    }

    private func finish(_ job: Job, state: String) {
        let id = job.target.session
        guard jobs[id] === job else { return }
        jobs.removeValue(forKey: id)
        counters[state, default: 0] += 1
        let mcpConfirmed = job.mcp && state == "confirmed"
        if mcpConfirmed { counters["mcpConfirmed", default: 0] += 1 }
        let current = targets[id] == job.target
        let now = ProcessInfo.processInfo.systemUptime
        if current {
            nextCheck[id] = now + (state == "held" || state == "unavailable" ? 2 : 12)
            if state == "held" {
                held.insert(id)
                useScreen.remove(id)
            } else {
                held.remove(id)
                if job.reservation == nil && (state != "idle" || job.waitingScreen) { useScreen.insert(id) }
            }
        }
        if let (session, approval) = job.reservation {
            engine?.finishCodexApproval(session, approval: approval, confirmed: state == "confirmed")
            if current { engine?.requestApprovalScreen(session) }
        }
        // Several MCP calls can share a waitingOnApproval edge. A fresh read
        // after each acknowledgement drains them without replaying an answer.
        if current && (job.followUp || mcpConfirmed) && socket != nil {
            check(id)
        } else if current && state != "held" && job.reservation == nil && job.waitingScreen {
            engine?.scheduleScreenApproval(id)
        }
    }

    deinit { socket?.close() }
}
