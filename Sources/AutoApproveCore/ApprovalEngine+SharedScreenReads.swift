import Foundation

extension ApprovalEngine {
    enum TextObservationSource { case monitor, viewer, group }

    struct TextObservationKey: Equatable {
        let generation: String
        let connection: UUID?
        let observationEpoch: UInt64
        let automationEpoch: UInt64
        let conversationStart: Date?
    }

    final class TextObservationFlight {
        let started = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let source: TextObservationSource
        let read: Task<(TerminalSnapshot, Set<String>), Error>
        var waiters = Set<UUID>()
        var targetIDs: [String] = []
        init(source: TextObservationSource, read: Task<(TerminalSnapshot, Set<String>), Error>) {
            self.source = source
            self.read = read
        }
    }

    struct SharedTextObservation {
        var snapshot = TerminalSnapshot()
        var deferred = Set<String>()
        var dates: [String: Date] = [:]
        var reused = Set<String>()
        var invalidated = Set<String>()
    }

    func textObservationKey(_ session: AgentSession, _ host: ScreenHost) -> TextObservationKey {
        TextObservationKey(generation: remoteGeneration(session, host: host), connection: screenConnections[host]?.connectID,
                           observationEpoch: observationEpoch, automationEpoch: automationRuntime.epoch(session.id),
                           conversationStart: groupConversationStarts[session.id]?.since)
    }

    /// Read-only text consumers share an exact process binding. Presentation, title identity
    /// and all input checks have their own readers. Only successful, unambiguous rows are cached.
    func observeTerminalText(_ targets: [AgentSession], host: ScreenHost, adapter: ScreenHostAdapter,
                             source: TextObservationSource, waitForSlot: Bool = true, reuseCompleted: Bool = true,
                             monitor: MonitorReadProgress? = nil, requiredAfter: [String: TimeInterval] = [:]) async throws -> SharedTextObservation {
        let requests = targets.map { ScreenTarget(tty: $0.tty, handle: $0.screenHandle, sourcePID: $0.pid, sourceStarted: $0.started) }
        func read(_ requests: [ScreenTarget]) async throws -> (TerminalSnapshot, Set<String>) {
            if source == .monitor { return try await adapter.readMonitor(requests, host: host, waitForSlot: waitForSlot,
                                                                        progress: monitor ?? MonitorReadProgress()) }
            return (try await adapter.readForValidation(requests, host: host), [])
        }
        let started = Date()
        guard !targets.isEmpty else { return SharedTextObservation() }
        let keys = Dictionary(targets.map { ($0.id, textObservationKey($0, host)) }, uniquingKeysWith: { first, _ in first })
        guard [.terminal, .iterm].contains(host), Set(requests.map(\.tty)).count == requests.count,
              !targets.contains(where: { userInputHasPriority($0.id) }) else {
            let (snapshot, deferred) = try await read(requests)
            try Task.checkCancellation()
            var result = SharedTextObservation(snapshot: snapshot, deferred: deferred)
            for target in targets {
                guard !remoteInputStopped, let current = sessions[target.id], remoteCanRead(current), current.terminal == host.kind,
                      keys[target.id] == textObservationKey(current, host) else {
                    result.invalidated.insert(target.id)
                    continue
                }
                result.dates[target.id] = started
            }
            if source == .viewer, !result.invalidated.isEmpty { throw RemoteHTTPError(409, "원본 터미널 연결이 바뀌었습니다.") }
            return result
        }
        let waiter = UUID()
        var result = SharedTextObservation()
        var needed: [ScreenTarget] = []
        var missing: [AgentSession] = []
        var flights: [ObjectIdentifier: (TextObservationFlight, [AgentSession])] = [:]
        func join(_ flight: TextObservationFlight, _ target: AgentSession) {
            flight.waiters.insert(waiter)
            flights[ObjectIdentifier(flight), default: (flight, [])].1.append(target)
        }
        for (target, request) in zip(targets, requests) {
            if reuseCompleted, requiredAfter[target.id] == nil, let cached = textObservationFrames[target.id], cached.key == keys[target.id],
               source != .monitor || cached.source != .monitor,
               (0..<0.18).contains(started.timeIntervalSince(cached.date)) {
                result.snapshot.screens.append(cached.screen)
                result.dates[target.id] = cached.date
                result.reused.insert(target.id)
            } else if let pending = textObservationFlights[target.id], pending.key == keys[target.id], !pending.flight.read.isCancelled {
                if let since = requiredAfter[target.id], pending.flight.uptime < since {
                    // Do not await or replace the earlier viewer. This tab
                    // keeps its wakeup and gets a fresh monitor pass.
                    result.deferred.insert(target.tty)
                } else {
                    join(pending.flight, target)
                    result.reused.insert(target.id)
                }
            } else {
                needed.append(request)
                missing.append(target)
            }
        }
        if !needed.isEmpty {
            let requested = needed
            let flight = TextObservationFlight(source: source, read: Task { try await read(requested) })
            flight.targetIDs = missing.map(\.id)
            for target in missing {
                textObservationFlights[target.id] = (keys[target.id]!, flight)
                join(flight, target)
            }
        }
        let cachedIDs = Set(result.dates.keys)
        let joined = Array(flights.values)
        func release() {
            for (flight, _) in joined {
                guard flight.waiters.remove(waiter) != nil, flight.waiters.isEmpty else { continue }
                flight.read.cancel()
                for id in flight.targetIDs where textObservationFlights[id]?.flight === flight {
                    textObservationFlights.removeValue(forKey: id)
                }
            }
        }
        defer { release() }
        return try await withTaskCancellationHandler {
            if !result.reused.isEmpty, let original = targets.first {
                if let capture = nativeWindowCapture(for: original) {
                    guard try await capture.checkAutomationPermission() else { throw TerminalAdapterError.permissionDenied }
                } else if adapter.usesHostIPC {
                    guard try await HostAutomationPermission.check(host) else { throw TerminalAdapterError.permissionDenied }
                }
                if source == .viewer {
                    let verifier = remoteProcessVerifier
                    guard try await Task.detached(priority: .userInitiated, operation: { try verifier(original) }).value else {
                        throw RemoteHTTPError(409, "원본 터미널 프로세스가 바뀌었습니다.")
                    }
                }
            }
            for (flight, members) in joined {
                let batch: TerminalSnapshot, deferred: Set<String>
                do { (batch, deferred) = try await flight.read.value }
                catch {
                    try Task.checkCancellation()
                    guard source != .viewer, members.count < targets.count,
                          !(error is TerminalAdapterError), !(error is AutomationIPC.Failure),
                          !(error is AutomationIPC.ReadNotStarted), !(error is CancellationError) else { throw error }
                    for member in members {
                        result.snapshot.failures.append(.init(tty: member.tty, message: error.localizedDescription))
                    }
                    continue
                }
                try Task.checkCancellation()
                let requested = Set(members.map(\.tty))
                let rows = Dictionary(grouping: batch.screens.filter { requested.contains($0.tty) }, by: \.tty)
                result.snapshot.screens += rows.values.flatMap { $0 }
                result.snapshot.failures += batch.failures.filter { $0.tty.map(requested.contains) ?? true }
                result.deferred.formUnion(deferred.intersection(requested))
                for member in members {
                    let id = member.id
                    // Another reader may have already published this flight. An input
                    // invalidation clears both the pending binding and its cached row.
                    guard textObservationFlights[id]?.flight === flight else {
                        result.invalidated.insert(id)
                        continue
                    }
                    result.dates[id] = flight.started
                    if let key = keys[id], let frames = rows[member.tty], frames.count == 1,
                       !result.deferred.contains(member.tty), !batch.failures.contains(where: { $0.tty == nil || $0.tty == member.tty }) {
                        textObservationFrames[id] = (key, flight.source, frames[0], flight.started)
                    }
                }
            }
            try Task.checkCancellation()
            // A slow permission check or another TTY in this batch may have aged
            // a completed row while suspended. Replace just those rows once.
            let expired = targets.filter { !result.invalidated.contains($0.id) && cachedIDs.contains($0.id) && Date().timeIntervalSince(result.dates[$0.id] ?? .distantPast) >= 0.18 }
            if !expired.isEmpty {
                let fresh = try await observeTerminalText(expired, host: host, adapter: adapter, source: source,
                                                         waitForSlot: waitForSlot, reuseCompleted: false, requiredAfter: requiredAfter)
                let ttys = Set(expired.map(\.tty))
                result.snapshot.screens.removeAll { ttys.contains($0.tty) }
                result.snapshot.screens.append(contentsOf: fresh.snapshot.screens)
                result.snapshot.failures.append(contentsOf: fresh.snapshot.failures)
                result.deferred.formUnion(fresh.deferred)
                result.dates.merge(fresh.dates) { _, latest in latest }
                result.reused.subtract(expired.map(\.id))
                result.reused.formUnion(fresh.reused)
                result.invalidated.formUnion(fresh.invalidated)
            }
            // A reset, input or disconnect for one tab cannot fail the host or
            // discard other tabs read in the same batch.
            for target in targets {
                guard !remoteInputStopped, let live = sessions[target.id], remoteCanRead(live), live.terminal == host.kind,
                      keys[target.id] == textObservationKey(live, host),
                      !result.reused.contains(target.id) || !userInputHasPriority(target.id),
                      !cachedIDs.contains(target.id) || textObservationFrames[target.id]?.date == result.dates[target.id] else {
                    result.invalidated.insert(target.id)
                    continue
                }
            }
            if !result.invalidated.isEmpty {
                if source == .viewer { throw RemoteHTTPError(409, "원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.") }
                let invalidTTYs = Set(targets.filter { result.invalidated.contains($0.id) }.map(\.tty))
                result.snapshot.screens.removeAll { invalidTTYs.contains($0.tty) }
                for id in result.invalidated { result.dates.removeValue(forKey: id) }
            }
            return result
        } onCancel: {
            Task { @MainActor in release() }
        }
    }
}
