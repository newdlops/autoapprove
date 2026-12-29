import Foundation

/// Only these identifiers and wait flags leave the socket reader. A status
/// change can wake an existing reader, never serve as an approval request.
package struct CodexStatusEvent: Sendable {
    package enum State: Equatable, Sendable { case waiting, clear, started(UUID) }
    package let thread: UUID
    package let state: State
    let received = Date()
    let uptime = ProcessInfo.processInfo.systemUptime

    package static func decode(_ data: Data) -> Self? {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? JSONObject,
              message["id"] == nil, let params = message["params"] as? JSONObject else { return nil }
        switch message["method"] as? String {
        case "thread/started":
            guard let row = params["thread"] as? JSONObject,
                  let id = (row["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let parent = (row["parentThreadId"] as? String).flatMap(UUID.init(uuidString:)),
                  parent != id else { return nil }
            return Self(thread: id, state: .started(parent))
        case "thread/status/changed":
            guard let id = (params["threadId"] as? String).flatMap(UUID.init(uuidString:)),
                  let status = params["status"] as? JSONObject, let type = status["type"] as? String else { return nil }
            switch type {
            case "active":
                guard let flags = status["activeFlags"] as? [String] else { return nil }
                return Self(thread: id, state: flags.contains("waitingOnApproval") ? .waiting : .clear)
            case "idle", "notLoaded", "systemError": return Self(thread: id, state: .clear)
            default: return nil
            }
        default: return nil
        }
    }
}

/// Local to one connection. Retire a waiting edge on its matching clear so
/// that a second request in the same turn wakes the monitor again.
package struct CodexStatusEdges {
    private var parents: [UUID: UUID] = [:]
    private var waiting: [UUID: String] = [:]

    package init() {}

    package mutating func changed(_ event: CodexStatusEvent, owners: [UUID: Set<String>]) -> String? {
        switch event.state {
        case .started(let parent):
            if parents.count < 4096 { parents[event.thread] = parent }
            return nil
        case .clear:
            guard waiting.removeValue(forKey: event.thread) != nil else { return nil }
        case .waiting:
            guard waiting[event.thread] == nil, waiting.count < 4096 else { return nil }
        }
        var cursor = event.thread, seen = Set<UUID>()
        while seen.count < 64, seen.insert(cursor).inserted {
            if let candidates = owners[cursor] {
                guard candidates.count == 1, let owner = candidates.first else { return nil }
                if event.state == .waiting { waiting[event.thread] = owner }
                else if waiting.values.contains(owner) { return nil }
                return owner
            }
            guard let parent = parents[cursor] else { return nil }
            cursor = parent
        }
        return nil
    }
}

/// A single passive connection per live Codex home, independent of window
/// visibility. The ordinary screen and subtree polls also run during reconnect.
@MainActor final class CodexStatusObserver {
    struct Target: Hashable, Sendable {
        let sessionID: String
        let pid: Int32
        let tty: String
        let thread: UUID
        let home: String
    }
    struct Subscription {
        let targets: Set<Target>
        let task: Task<Void, Never>
    }
    private var subscriptions: [String: Subscription] = [:]
    private var connected: [String: Set<Target>] = [:]
    private var recheckAfter: [String: TimeInterval] = [:]
    private var pendingReads: [String: TimeInterval] = [:]
    private var confirmedReads = 0
    private var lastReadMS = 0
    private var maxReadMS = 0
    private var wakes = 0
    private var disconnects = 0
    var diagnostics: JSONObject {
        ["servers": subscriptions.count, "connected": connected.count,
         "targets": subscriptions.values.reduce(0) { $0 + $1.targets.count },
         "verifiedTargets": connected.values.reduce(0) { $0 + $1.count },
         "wakeups": wakes, "disconnects": disconnects, "screenReads": confirmedReads,
         "lastScreenReadMS": lastReadMS, "maxScreenReadMS": maxReadMS]
    }

    // Count only successful reads started after the signal. This measures
    // end-to-end read latency, not whether a prompt was present or approved.
    func confirmedScreen(_ id: String, started: TimeInterval) {
        guard let since = pendingReads[id], started >= since else { return }
        pendingReads.removeValue(forKey: id)
        confirmedReads += 1
        lastReadMS = Int((ProcessInfo.processInfo.systemUptime - since) * 1000)
        maxReadMS = max(maxReadMS, lastReadMS)
    }

    private nonisolated static func open(_ home: String, targets: Set<Target>) throws -> (AsyncStream<CodexStatusEvent>, Set<Target>) {
        try Task.checkCancellation()
        guard targets.contains(where: { CodexServerLocation.connectedHome(pid: $0.pid, hints: [home]) == home }) else {
            throw CancellationError()
        }
        let connection = try CodexQueueConnection(home: home, timeout: 3)
        let peer = try connection.peerProcessID()
        let verified = targets.filter {
            CodexServerLocation.connectedHome(pid: $0.pid, hints: [home], peerPID: peer) == home
        }
        guard !verified.isEmpty else { throw CancellationError() }
        try Task.checkCancellation()
        return (connection.statusStream(), verified)
    }

    func update(_ targets: Set<Target>, engine: ApprovalEngine) {
        let groups = Dictionary(grouping: targets, by: \.home).mapValues { Set($0) }
        let now = ProcessInfo.processInfo.systemUptime
        for home in Array(subscriptions.keys) {
            guard groups[home] != subscriptions[home]?.targets || (recheckAfter[home] ?? .infinity) <= now else { continue }
            subscriptions.removeValue(forKey: home)?.task.cancel()
            removeConnection(home)
        }
        for (home, members) in groups where subscriptions[home] == nil {
            let task = Task(priority: .userInitiated) { [weak self, weak engine] in
                var delay = 1
                while !Task.isCancelled {
                    let start = ProcessInfo.processInfo.systemUptime
                    do {
                        let opening = Task.detached(priority: .userInitiated) { try Self.open(home, targets: members) }
                        let (events, verified) = try await withTaskCancellationHandler { try await opening.value } onCancel: { opening.cancel() }
                        if !Task.isCancelled {
                            self?.connected[home] = verified
                            // One CLI may still be attaching after a server restart.
                            if verified != members { self?.recheckAfter[home] = start + 30 }
                        }
                        var edges = CodexStatusEdges()
                        for await event in events {
                            guard !Task.isCancelled, let engine, let self else { return }
                            guard (0..<3).contains(ProcessInfo.processInfo.systemUptime - event.uptime) else { continue }
                            var owners: [UUID: Set<String>] = [:]
                            for member in verified {
                                guard let current = engine.sessions[member.sessionID], engine.statusTarget(current) == member else { continue }
                                owners[member.thread, default: []].insert(member.sessionID)
                                if let snapshot = current.codexActivity, UUID(uuidString: snapshot.parent.id) == member.thread {
                                    for child in snapshot.children where child.notLoaded != true {
                                        if let id = UUID(uuidString: child.id) { owners[id, default: []].insert(member.sessionID) }
                                    }
                                }
                            }
                            guard let id = edges.changed(event, owners: owners) else { continue }
                            self.wakes += 1
                            self.pendingReads[id] = event.state == .waiting ? event.uptime : nil
                            engine.codexStatusChanged(id, event: event)
                        }
                    } catch { /* The periodic readers remain available. */ }
                    guard !Task.isCancelled, self != nil, engine != nil else { return }
                    self?.removeConnection(home)
                    self?.disconnects += 1
                    if ProcessInfo.processInfo.systemUptime - start >= 30 { delay = 1 }
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    delay = min(15, delay * 2)
                }
            }
            subscriptions[home] = Subscription(targets: members, task: task)
        }
    }

    private func removeConnection(_ home: String) {
        recheckAfter.removeValue(forKey: home)
        guard let members = connected.removeValue(forKey: home) else { return }
        for member in members { pendingReads.removeValue(forKey: member.sessionID) }
    }

    deinit { for item in subscriptions.values { item.task.cancel() } }
}
