import Foundation
import AutoApproveCore
import os

final class ObservationReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[String]] = []
    private let releases: [DispatchSemaphore]

    init(blocking count: Int) {
        releases = (0..<count).map { _ in DispatchSemaphore(value: 0) }
    }

    var reads: [[String]] { lock.withLock { batches } }

    func enter(_ batch: [String]) throws -> Int {
        let index = lock.withLock { batches.append(batch); return batches.count - 1 }
        if index < releases.count, releases[index].wait(timeout: .now() + 8) != .success {
            throw AppError.message("Observation read did not resume")
        }
        return index
    }

    func release(_ index: Int) { releases[index].signal() }

    func waitForReads(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while reads.count < count {
            guard ContinuousClock.now < deadline else { throw AppError.message("Missing observation read") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    var adapter: ScreenHostAdapter {
        ScreenHostAdapter(screens: { targets in
            let index = try self.enter(targets.map(\.tty).sorted())
            return .init(screens: targets.map { .init(tty: $0.tty, contents: "fixture", title: "read-\(index)") })
        }, approve: { _, _, _ in .missingTarget }, reveal: { _ in nil })
    }
}

@MainActor
final class SharedTTYFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let engine: ApprovalEngine
    let gate: ObservationReadGate
    private let processes: OSAllocatedUnfairLock<[ProcessRecord]>
    private(set) var sessions: [AgentSession]

    init(host: ScreenHost = .terminal, count: Int = 1, blocking: Int = 0) async throws {
        let records = Array(ProcessDiscovery.parse("""
        91201 1 ttys921 91201 91201 Wed Oct 28 22:00:00 2026 /fixture/claude
        91202 1 ttys922 91202 91202 Wed Oct 28 22:01:00 2026 /fixture/claude
        91203 1 ttys923 91203 91203 Wed Oct 28 22:02:00 2026 /fixture/claude
        """).prefix(count))
        let processes = OSAllocatedUnfairLock(initialState: records)
        self.processes = processes
        sessions = records.map { AgentSession(id: $0.key, agent: .claude, pid: $0.pid, started: $0.started,
                                              tty: "/dev/" + $0.tty, cwd: "/fixture", terminal: host.kind) }
        let gate = ObservationReadGate(blocking: blocking)
        self.gate = gate
        let adapter = ScreenHostAdapter(screens: { targets in
            let read = try gate.enter(targets.map(\.tty).sorted())
            return .init(screens: targets.map { .init(tty: $0.tty, contents: "read-\(read) \($0.tty)", title: "read-\(read)") })
        }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
        engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { processes.withLock { $0 } }, screenAdapters: [host: adapter],
            terminalInputAvailable: { false }, isolateByDefault: true, nativeKeyboardActivity: .inactive)
        await engine.connectScreenHost(host)
        engine.updateDiscovery(sessions, records: records)
    }

    func frame(_ index: Int = 0, textOnly: Bool = true, requireFresh: Bool = false) async throws -> RemoteTerminalFrame {
        try await engine.remoteTerminal(sessionID: sessions[index].id, realtime: true, textOnly: textOnly, requireFresh: requireFresh)
    }

    func replaceFirstProcess() {
        let replacement = ProcessDiscovery.parse("91201 1 ttys921 91201 91201 Wed Oct 28 23:00:00 2026 /fixture/claude")[0]
        sessions[0].id = replacement.key
        sessions[0].started = replacement.started
        let live = processes.withLock { records in records[0] = replacement; return records }
        engine.updateDiscovery(sessions, records: live)
    }

    func stop() {
        engine.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

extension ApprovalTests {
    func testConcurrentMonitorAndViewersShareOneTTYRead() async throws {
        for host in [ScreenHost.terminal, .iterm] {
            let fixture = try await SharedTTYFixture(host: host, blocking: 1)
            defer { fixture.gate.release(0); fixture.stop() }
            let monitor = Task { await fixture.engine.refreshScreenHost(host) }
            try await fixture.gate.waitForReads(1)
            let viewers = (0..<4).map { _ in Task { try await fixture.frame(textOnly: host == .terminal) } }
            for _ in viewers { await Task.yield() }
            fixture.gate.release(0)
            await monitor.value
            for viewer in viewers {
                try expectEqual(try await viewer.value.screen, "read-0 " + fixture.sessions[0].tty)
            }
            try expectEqual(fixture.gate.reads, [[fixture.sessions[0].tty]])
        }
    }

    func testGroupBatchesShareOnlyOverlappingTTYReads() async throws {
        let fixture = try await SharedTTYFixture(count: 3, blocking: 1)
        defer { fixture.gate.release(0); fixture.stop() }
        let sessions = fixture.sessions, engine = fixture.engine
        let first = Task { await engine.readGroupStatusBatch([sessions[0], sessions[1]], host: .terminal) }
        try await fixture.gate.waitForReads(1)
        let second = Task { await engine.readGroupStatusBatch([sessions[1], sessions[2]], host: .terminal) }
        try await fixture.gate.waitForReads(2)
        fixture.gate.release(0)
        await first.value
        await second.value
        try expectEqual(fixture.gate.reads, [[sessions[0].tty, sessions[1].tty], [sessions[2].tty]])
        for index in sessions.indices {
            let expected = index == 2 ? 1 : 0
            try expectEqual(try await fixture.frame(index).screen, "read-\(expected) " + sessions[index].tty)
        }
        try expectEqual(fixture.gate.reads.count, 2, "The viewer must share the completed group observations")
    }

    private var observationRecords: [ProcessRecord] {
        ProcessDiscovery.parse("""
        21091 1 ttys091 21091 21091 Wed Oct 28 22:00:00 2026 /fixture/claude
        21092 1 ttys092 21092 21092 Wed Oct 28 22:01:00 2026 /fixture/claude
        21093 1 ttys093 21093 21093 Wed Oct 28 22:02:00 2026 /fixture/claude
        """)
    }

    func testOverlappingRefreshWaitsForDiscovery() async throws {
        let gate = ObservationReadGate(blocking: 1), records = observationRecords
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { _ = try gate.enter([]); return records }, isolateByDefault: true)
        defer { gate.release(0); engine.stop() }
        let first = Task { await engine.refresh() }
        try await gate.waitForReads(1)
        let waiters = (0..<8).map { _ in Task { () -> Bool in
            await engine.refresh()
            return engine.initialDiscoveryComplete && engine.snapshot.sessions.contains { $0.id == records[0].key }
        } }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        gate.release(0)
        await first.value
        for waiter in waiters { try expect(await waiter.value) }
        try expectEqual(gate.reads.count, 1)
    }

    func testHookDiscoveryProtectsNewClaudeSessionDuringRefresh() async throws {
        let records = observationRecords, gate = ObservationReadGate(blocking: 1), single = ObservationReadGate(blocking: 0)
        let added = ProcessDiscovery.parse("""
        70370 1 ?? 70370 0 Sat Sep 19 16:55:10 2026 /fixture/ClaudeCode.app/Contents/MacOS/claude
        70371 70370 ttys099 70371 70371 Sat Sep 19 16:55:12 2026 claude
        """)
        let worker = added[1]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { try gate.enter([]) == 0 ? records : records + added }, isolateByDefault: true,
            singleProcessReader: { pid in _ = try single.enter([String(pid)]); return added.filter { $0.pid == pid } })
        defer { gate.release(0); engine.stop() }
        let stale = Task { await engine.refresh() }
        try await gate.waitForReads(1)
        _ = engine.handleHook(["hook_event_name":"SessionStart", "session_id":"fixture", "requestID":"start",
                               "agentPID":worker.pid, "agentStarted":worker.started, "tty":"/dev/ttys099", "cwd":"/tmp"])
        gate.release(0)
        await stale.value
        let session = engine.snapshot.sessions.first { $0.id == worker.key }
        try expect(session?.channel == .hook && session?.phase != .ended)
        try expect(engine.snapshot.sessions.contains { $0.id == records[0].key })
        let inventoryReads = gate.reads.count, processReads = single.reads.count
        for index in 0..<3 {
            _ = engine.handleHook(["hook_event_name":"PostToolUse", "session_id":"fixture", "requestID":"after-\(index)",
                                   "agentPID":worker.pid, "agentStarted":worker.started, "tool_name":"Read"])
        }
        try expectEqual(gate.reads.count, inventoryReads, "A known worker must not rescan the process inventory")
        try expectEqual(Array(single.reads.dropFirst(processReads)), Array(repeating: [String(worker.pid)], count: 3))
        engine.updateDiscovery(ProcessDiscovery.sessions(records), records: records, claudeRegistrations: [])
        try expectEqual(engine.snapshot.sessions.first { $0.id == worker.key }?.phase, .ended)
    }

    func testSelectedRefreshRunsAcrossHostsAndKeepsQueuedTabs() async throws {
        let slow = ObservationReadGate(blocking: 1), fast = ObservationReadGate(blocking: 0)
        let records = observationRecords, directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { records }, screenAdapters: [.terminal: slow.adapter, .iterm: fast.adapter], isolateByDefault: true)
        defer { slow.release(0); engine.stop() }
        await engine.connectScreenHost(.terminal); await engine.connectScreenHost(.iterm)
        var live = ProcessDiscovery.sessions(records).sorted { $0.pid < $1.pid }
        for index in live.indices { live[index].terminal = index == 2 ? .iterm : .terminal }
        engine.updateDiscovery(live, records: records, claudeRegistrations: [])
        let mixed = Task { await engine.refresh(sessionIDs: [live[0].id, live[2].id]) }
        try await slow.waitForReads(1)
        try await fast.waitForReads(1)
        let same = Task { await engine.refresh(sessionIDs: [live[0].id]) }
        let other = Task { await engine.refresh(sessionIDs: [live[1].id]) }
        try await Task.sleep(for: .milliseconds(50))
        try expectEqual(slow.reads, [[live[0].tty]])
        slow.release(0)
        await mixed.value; await same.value; await other.value
        try expectEqual(slow.reads, [[live[0].tty], [live[1].tty]])
        try expectEqual(fast.reads, [[live[2].tty]])
    }

    func testReconnectDiscardsOldGenerationAndCompletes() async throws {
        let gate = ObservationReadGate(blocking: 2), records = observationRecords
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: .init(directory: directory), claudeRegistryReader: { _ in [] },
            processReader: { records }, screenAdapters: [.terminal: gate.adapter], isolateByDefault: true)
        defer { gate.release(0); gate.release(1); engine.stop() }
        var live = ProcessDiscovery.sessions(records)
        for index in live.indices { live[index].terminal = .terminal }
        engine.updateDiscovery(live, records: records, claudeRegistrations: [])
        let old = Task { await engine.connectScreenHost(.terminal) }
        try await gate.waitForReads(1)
        engine.disconnectScreenHost(.terminal)
        let current = Task { await engine.connectScreenHost(.terminal) }
        await Task.yield()
        gate.release(0)
        try await gate.waitForReads(2)
        await old.value
        try expect(!engine.snapshot.health.screen(.terminal).connected)
        try expect(!engine.snapshot.sessions.contains { $0.terminalTitle == "read-0" })
        gate.release(1)
        await current.value
        try expect(engine.snapshot.health.screen(.terminal).connected)
        try expect(engine.snapshot.sessions.filter { live.map(\.id).contains($0.id) }.allSatisfy { $0.terminalTitle == "read-1" })
        try expectEqual(gate.reads.count, 2)
    }
}
