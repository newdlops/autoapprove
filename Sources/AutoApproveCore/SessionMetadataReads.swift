import Foundation

final class SessionMetadataReads: Sendable {
    static let limit = 4
    private let permits = Permits()

    /// One budget for all overlapping callers, including work that suspends on
    /// server I/O. Never block a cooperative thread waiting for a slot.
    private actor Permits {
        private struct Waiter {
            let id: UUID
            let priority: TaskPriority
            let continuation: CheckedContinuation<Void, Error>
        }
        private var used = 0
        private var waiting: [Waiter] = []

        func take(_ priority: TaskPriority) async throws {
            try Task.checkCancellation()
            if used < SessionMetadataReads.limit { used += 1; return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    waiting.append(Waiter(id: id, priority: priority, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        private func cancel(_ id: UUID) {
            if let index = waiting.firstIndex(where: { $0.id == id }) {
                waiting.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
        func release() {
            guard let index = waiting.indices.max(by: { waiting[$0].priority < waiting[$1].priority }) else {
                used -= 1
                return
            }
            waiting.remove(at: index).continuation.resume()
        }
    }

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "AutoApprove.session-metadata"
        queue.maxConcurrentOperationCount = SessionMetadataReads.limit
        return queue
    }()

    func map<Input: Sendable, Output: Sendable>(_ inputs: [Input], priority: TaskPriority,
        read: @escaping @Sendable (Input) -> Output) async throws -> [Output] {
        try await mapAsync(inputs, priority: priority) { [queue] input in
            await withCheckedContinuation { continuation in
                let operation = BlockOperation { continuation.resume(returning: read(input)) }
                operation.qualityOfService = priority >= .userInitiated ? .userInitiated : .utility
                operation.queuePriority = priority >= .userInitiated ? .high : .normal
                queue.addOperation(operation)
            }
        }
    }

    /// Apply the same fan-out limit to suspending server reads without blocking a worker.
    func mapAsync<Input: Sendable, Output: Sendable>(_ inputs: [Input], priority: TaskPriority,
        read: @escaping @Sendable (Input) async throws -> Output) async throws -> [Output] {
        try await withThrowingTaskGroup(of: (Int, Output).self) { tasks in
            func schedule(_ index: Int) {
                let input = inputs[index]
                tasks.addTask(priority: priority) { [permits] in
                    try await permits.take(priority)
                    let value: Output
                    do {
                        try Task.checkCancellation()
                        value = try await read(input)
                    } catch {
                        await permits.release()
                        throw error
                    }
                    await permits.release()
                    try Task.checkCancellation()
                    return (index, value)
                }
            }
            var next = min(queue.maxConcurrentOperationCount, inputs.count)
            for index in 0..<next { schedule(index) }
            var results: [(Int, Output)] = []
            while let result = try await tasks.next() {
                results.append(result)
                if next < inputs.count { schedule(next); next += 1 }
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

/// The process inventory and environment are fresh for every caller. A new
/// server at the same path must not join work still reading the old server.
struct SessionMetadataInput {
    struct Server: Equatable, Sendable {
        let home: String
        let device: dev_t?
        let inode: ino_t?

        init(home: String) {
            self.home = home
            var info = stat()
            if let path = CodexQueueConnection.socketPath(home: home), lstat(path, &info) == 0 {
                device = info.st_dev
                inode = info.st_ino
            } else {
                device = nil
                inode = nil
            }
        }
    }

    let session: AgentSession
    let process: ProcessRecord
    let environment: [String: String]?
    let server: Server?

    static func prepare(_ inputs: [(AgentSession, ProcessRecord)], environments: [Int32: [String: String]]?,
                        codexEnvironment: (ProcessRecord) -> [String: String]?) -> [Self] {
        var servers: [String: Server] = [:]
        return inputs.map { session, record in
            let environment = environments.map { $0[record.pid] } ??
                (session.agent == .codex ? codexEnvironment(record) : ProcessEnvironment.read(record))
            var server: Server?
            if session.agent == .codex, let environment {
                let path = environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
                if let existing = servers[path] { server = existing }
                else if let home = CodexGroupIdentity.home(environment: environment) {
                    server = Server(home: home)
                    servers[path] = server
                }
            }
            return Self(session: session, process: record, environment: environment, server: server)
        }
    }
}

/// Passive consumers can request different subsets in different orders. Only
/// share overlapping work. Completed results, including failures, never remain
/// in this table. Each consumer still verifies its own process and tab.
@MainActor final class SessionMetadataObservations {
    struct Key: Equatable {
        let process: ProcessRecord
        let parent: ProcessRecord?
        let terminal: TerminalKind
        let cwd: String
        let title: String?
        let environment: [String: String]?
        let server: SessionMetadataInput.Server?
        let binding: String?
        let saved: CodexSessionDirectory?
        let excluded: Set<UUID>
        let mcp: UUID?
        let clearTarget: SessionGroupClearTarget?
        let transition: CodexAccountTransitionState?
        let hook: UUID?
        let clear: Date?
        let conversation: Date?
        let automation: UInt64
    }

    typealias Rows = [String: SessionGroupLiveSession]
    private final class Batch {
        let token: UUID
        let task: Task<Rows, Error>
        var waiters = Set<UUID>()

        init(token: UUID, task: Task<Rows, Error>) {
            self.token = token
            self.task = task
        }
    }
    private var pending: [String: (key: Key, batch: Batch)] = [:]

    func invalidate() {
        for entry in pending.values { entry.batch.task.cancel() }
        pending.removeAll()
    }

    func read(_ inputs: [SessionMetadataInput], key: (SessionMetadataInput) -> Key,
              fetch: @escaping @MainActor ([SessionMetadataInput]) async throws -> Rows) async throws -> Rows {
        try Task.checkCancellation()
        var joins: [UUID: (batch: Batch, ids: [String])] = [:]
        var missing: [SessionMetadataInput] = []
        var keys: [String: Key] = [:]
        for input in inputs {
            let id = input.session.id, identity = key(input)
            if let current = pending[id], current.key == identity, !current.batch.task.isCancelled {
                joins[current.batch.token, default: (current.batch, [])].ids.append(id)
            } else {
                missing.append(input)
                keys[id] = identity
            }
        }
        if !missing.isEmpty {
            let token = UUID()
            let task = Task { [missing] in
                defer {
                    for input in missing where pending[input.session.id]?.batch.token == token {
                        pending[input.session.id] = nil
                    }
                }
                try Task.checkCancellation()
                return try await fetch(missing)
            }
            let batch = Batch(token: token, task: task)
            for (id, identity) in keys { pending[id] = (identity, batch) }
            joins[token] = (batch, Array(keys.keys))
        }
        // One consumer may be dismissed while another is still saving a
        // profile. Only the last cancellation can stop the underlying read.
        let waiter = UUID()
        let batches = Array(joins.values)
        for (batch, _) in batches { batch.waiters.insert(waiter) }
        return try await withTaskCancellationHandler {
            defer { for (batch, _) in batches { batch.waiters.remove(waiter) } }
            var rows: Rows = [:]
            for (batch, ids) in batches {
                let result = try await batch.task.value
                try Task.checkCancellation()
                for id in ids { rows[id] = result[id] }
            }
            return rows
        } onCancel: {
            Task { @MainActor in
                for (batch, _) in batches where batch.waiters.remove(waiter) != nil && batch.waiters.isEmpty {
                    batch.task.cancel()
                }
            }
        }
    }
}
