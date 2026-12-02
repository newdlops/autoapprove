#if DEBUG
import CSQLite
import Foundation
import Darwin
@testable import AutoApproveCore

extension ApprovalTests {
    func testRelayRedirectHeaders() async throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AppError.message("Fixture socket failed") }
        let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        listener.setCancelHandler { close(fd) }
        listener.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var request = [UInt8](repeating: 0, count: 4096)
            let count = recv(client, &request, request.count, 0)
            guard count > 0 else { return }
            let first = String(decoding: request.prefix(count), as: UTF8.self).hasPrefix("GET /start ")
            let status = first ? "302 Found\r\nLocation: /destination" : "200 OK"
            let reply = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = reply.withCString { send(client, $0, strlen($0), 0) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        listener.resume()
        defer { listener.cancel() }
        try expect(bound)
        let port = UInt16(bigEndian: address.sin_port)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let chunks = RelayHTTPChunks()
        let task = session.dataTask(with: URL(string: "http://127.0.0.1:\(port)/start")!)
        task.delegate = chunks
        task.resume()
        var statuses: [Int] = []
        for try await event in chunks.events {
            switch event {
            case .headers(let headers):
                statuses.append(headers.statusCode)
                try expectEqual(headers.value(forHTTPHeaderField: "Location"), "/destination")
            case .body: task.resume()
            }
        }
        try expectEqual(statuses, [302])
    }

    @MainActor func testMailboxWALReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let box = try SessionGroupMailbox(directory: directory)
        let changes = box.observeEvents()
        func pragma(_ sql: String) throws {
            let stmt = try box.statement("PRAGMA " + sql)
            defer { sqlite3_finalize(stmt) }
            var code = sqlite3_step(stmt)
            while code == SQLITE_ROW { code = sqlite3_step(stmt) }
            try expectEqual(code, SQLITE_DONE)
        }
        try pragma("wal_checkpoint(TRUNCATE)")
        try pragma("journal_mode=DELETE")
        try expectFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("group-messages.sqlite-wal").path))
        try pragma("journal_mode=WAL")
        let writer = try SessionGroupMailbox(directory: directory)
        let group = UUID()
        for (index, connection) in [writer, box, writer].enumerated() {
            let cursor = try box.events(group: group, after: 0).last?["cursor"] as? Int ?? 0
            let task = SessionGroupAssignment(groupID: group, workerMemberID: UUID(), parentMemberID: UUID(),
                workerSessionID: "worker", parentSessionID: "parent", task: "wake")
            let write = Task { @MainActor in
                try await Task.sleep(for: .milliseconds(30))
                try connection.taskEvent(task, kind: "event-\(index)")
            }
            let start = ProcessInfo.processInfo.systemUptime
            while try box.events(group: group, after: cursor).isEmpty {
                await changes.waitForChange(timeout: 2)
                try expect(ProcessInfo.processInfo.systemUptime - start < 0.25, "WAL watcher waited for fallback")
            }
            try await write.value
        }
    }

    @MainActor func testPacedHeartbeatDelivery() async throws {
        let frame = RemoteTerminalFrame(sessionID: "session", screen: "idle", revision: "r1", observedAt: Date(),
                                        keys: [], streamID: "stream", sequence: 1)
        let feeds = RemoteTerminalFeeds()
        defer { feeds.stop() }
        let subscription = try await feeds.subscribe(key: .init(session: "session", window: false), initial: { frame },
            observation: { { delay in try? await Task.sleep(for: .seconds(delay)) } }, responsive: { false }, read: { frame })
        var reads = 0
        let stream = try RemoteTerminalBodyStream(initial: frame, emitInitial: false, compact: true, paced: true,
            pacedRead: { timeout in
                reads += 1
                // Make each subscription timer slightly early to exercise the original clock race.
                return try await subscription.next(timeout: max(0.01, timeout - 0.08))
            }, read: { frame })
        defer { stream.cancel(); subscription.cancel() }
        for count in 1...3 {
            let start = ProcessInfo.processInfo.systemUptime
            let data: Data? = try await withCheckedThrowingContinuation { continuation in stream.next { continuation.resume(with: $0) } }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            try expect((1.8..<3).contains(elapsed), "Heartbeat gap \(elapsed)")
            try expect(String(decoding: data ?? Data(), as: UTF8.self).contains("event: alive"))
            try expectEqual(reads, count)
        }
    }

    @MainActor func testCodexHoldPublication() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try ApprovalEngine(paths: .init(directory: directory), processReader: { [] })
        defer { engine.stop() }
        let session = AgentSession(id: "owned-fixture", agent: .codex, pid: 9201, started: "start",
                                   tty: "/dev/ttys991", cwd: "/fixture", terminal: .iterm)
        engine.updateDiscovery([session], records: [])
        var last = engine.codexHoldRevision
        func changed(_ held: Bool) throws {
            try expect(engine.codexHoldRevision > last)
            try expectEqual(engine.codexApprovalHoldReason(sessionID: session.id) != nil, held)
            last = engine.codexHoldRevision
        }
        engine.cohortHeldSessionIDs.insert(session.id); try changed(true)
        engine.cohortHeldSessionIDs.removeAll(); try changed(false)
        engine.codexAttachmentActiveIDs.insert(session.id); try changed(true)
        engine.codexAttachmentActiveIDs.removeAll(); try changed(false)
        engine.codexMigrationHeldClients.insert(.init(pid: session.pid, started: session.started, tty: session.tty))
        try changed(true)
        engine.codexMigrationHeldClients.removeAll(); try changed(false)
        engine.updateDiscovery([session], records: [])
        try expectEqual(engine.codexHoldRevision, last)
    }

    func testPermissionObservationStartsQuiet() async throws {
        let gate = AutomationIPC()
        let allowed = try await HostAutomationPermission.check(gate: gate) {
            try gate.permission(host: "fixture", key: "uncached", cacheOnly: true) {
                Thread.sleep(forTimeInterval: 0.06)
                return 0
            }
        }
        try expect(allowed)
        try expectEqual(gate.snapshot().permissionJoined, 0)
        try expectEqual(gate.snapshot().permissions, 1)
        let signal = RemoteTerminalChangeSignal()
        let observer = signal.observe(initiallyPending: false)
        signal.notify()
        let start = ProcessInfo.processInfo.systemUptime
        await observer.waitForChange(timeout: 1)
        try expect(ProcessInfo.processInfo.systemUptime - start < 0.2, "Signal between registration and wait was lost")
        let quiet = ProcessInfo.processInfo.systemUptime
        await observer.waitForChange(timeout: 0.05)
        try expect(ProcessInfo.processInfo.systemUptime - quiet >= 0.04)
    }

    func testLegacyReceiptRecovery() async throws {
        for corrupt in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let legacy = directory.appendingPathComponent("web-requests.json")
            let record = RemoteReceipts.Receipt(id: "existing", fingerprint: "old", response: Data([7]), status: 201)
            let bytes = corrupt ? Data("{broken".utf8) : try JSONEncoder().encode([record,record])
            try bytes.write(to: legacy)
            let receipts = RemoteReceipts(directory: directory)
            let prior = try await receipts.reserve("existing", fingerprint: "different")
            if corrupt { try expectNil(prior) }
            else {
                try expectEqual(prior?.fingerprint, record.fingerprint)
                try expectEqual(prior?.response, record.response)
                try expectEqual(prior?.status, record.status)
            }
            try expectNil(try await receipts.reserve("new", fingerprint: "new fingerprint"))
            try await receipts.finish("new", status: 202, body: Data([9]))
            let reopened = RemoteReceipts(directory: directory)
            let replay = try await reopened.reserve("new", fingerprint: "other")
            try expectEqual(replay?.response, Data([9]))
            try expectEqual(replay?.status, 202)
            try expectEqual(try Data(contentsOf: legacy), bytes)
        }
    }

    func testParentContextValidatesWrappers() throws {
        let context = AutoApproveMCPServer.ParentContext()
        var records = ProcessDiscovery.index(ProcessDiscovery.parse("""
        9201 9202 ttys900 1 1 Wed Oct 28 12:00:00 2026 /bin/sh
        9202 9203 ttys900 1 1 Wed Oct 28 12:00:00 2026 /fixture/node
        9203 1 ttys900 1 1 Wed Oct 28 12:00:00 2026 /fixture/codex
        """))
        var reads = 0
        func resolve() -> ProcessRecord? {
            context.resolve(environment: [:], parentPID: { 9201 }, reader: { records[$0].map { [$0] } ?? [] },
                            readEnvironment: { _ in reads += 1; return ["CODEX_HOME": "/fixture/home"] }).agent
        }
        try expectEqual(resolve()?.pid, 9203)
        try expectEqual(resolve()?.pid, 9203)
        try expectEqual(reads, 1)
        records[9202]?.started = "replacement"
        try expectEqual(resolve()?.pid, 9203)
        try expectEqual(reads, 2)
        records[9202]?.parent = 1
        try expectNil(resolve())
    }
}
#endif
