import Foundation

final class RemoteTerminalChangeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private var value: UInt64 = 0
    var revision: UInt64 { lock.lock(); defer { lock.unlock() }; return value }
    var hasObservers: Bool { lock.lock(); defer { lock.unlock() }; return !observers.isEmpty }
    func add(_ callback: @escaping @Sendable () -> Void) -> UUID {
        lock.lock(); defer { lock.unlock() }; let id = UUID(); observers[id] = callback; return id
    }
    func remove(_ id: UUID) { lock.lock(); observers.removeValue(forKey:id); lock.unlock() }
    func notify() {
        lock.lock()
        value &+= 1
        guard !observers.isEmpty else { lock.unlock(); return }
        let callbacks = Array(observers.values)
        lock.unlock()
        callbacks.forEach { $0() }
    }
    func observe(initiallyPending: Bool = true) -> RemoteTerminalObservation {
        RemoteTerminalObservation(signal: self, initiallyPending: initiallyPending)
    }
}

final class RemoteTerminalObservation: @unchecked Sendable {
    private let lock = NSLock(), signal: RemoteTerminalChangeSignal
    private var token: UUID?
    private var pending: Bool
    private var waiter: (UUID, CheckedContinuation<Void,Never>)?
    private var timeout: Task<Void,Never>?
    private var cursorObservation: TerminalCursorObservation?
    fileprivate init(signal: RemoteTerminalChangeSignal, initiallyPending: Bool) {
        pending = initiallyPending
        self.signal = signal; token = signal.add { [weak self] in self?.changed() }
    }
    @MainActor func observeNativeCursor(_ changed: @escaping @Sendable () -> Void) {
        // Send the prepared first frame before discovering native AX elements.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            self?.cursorObservation = TerminalCursorObservation(changed: changed)
        }
    }
    private func changed() {
        lock.lock(); let current = waiter; pending = current == nil; waiter = nil
        let timer = timeout; timeout = nil; lock.unlock()
        timer?.cancel(); current?.1.resume()
    }
    private func release(_ id: UUID) {
        lock.lock(); let current = waiter?.0 == id ? waiter : nil
        if current != nil { waiter = nil; timeout?.cancel(); timeout = nil }
        lock.unlock(); current?.1.resume()
    }
    func waitForChange(timeout interval: TimeInterval) async {
        await waitForChange(timeout: interval as TimeInterval?)
    }
    /// Park until a source changes or the owning task is cancelled. This is
    /// used for inactive pollers whose work can only become due after an
    /// explicit state-change signal; a periodic timeout would only wake them
    /// to confirm that they still have nothing to do.
    func waitForChange() async {
        await waitForChange(timeout: nil)
    }
    private func waitForChange(timeout interval: TimeInterval?) async {
        let id = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                lock.lock()
                if pending || Task.isCancelled { pending = false; lock.unlock(); continuation.resume(); return }
                waiter = (id,continuation)
                if let interval {
                    timeout = Task { [weak self] in
                        do { try await Task.sleep(for:.seconds(max(0.01,interval))) } catch { return }
                        self?.release(id)
                    }
                } else {
                    timeout = nil
                }
                lock.unlock()
            }
        }, onCancel:{ [weak self] in self?.release(id) })
    }
    deinit { if let token { signal.remove(token) }; timeout?.cancel(); waiter?.1.resume() }
}

public enum RemoteTerminalPolling {
    public static func interval(unchanged: Int, responsive: Bool) -> TimeInterval {
        guard !responsive else { return 0.15 }
        // Source-change signals deliver changed screens immediately. Allow one
        // short confirmation after a change, then wait for the same two-second
        // cadence as the compact liveness event instead of rereading a stable
        // terminal at 0.15/0.3/0.6-second intervals inside one heartbeat window.
        return unchanged <= 0 ? 0.5 : 2
    }

    /// Preserve the configured start-to-start cadence when reads are fast. If a
    /// slow source exceeds that cadence, wait one interval after completion
    /// instead of immediately issuing another expensive native read.
    public static func delayAfterRead(interval: TimeInterval, elapsed: TimeInterval) -> TimeInterval {
        let cadence = interval.isFinite ? max(0.1, interval) : 0.1
        guard elapsed.isFinite, elapsed >= 0 else { return cadence }
        return elapsed >= cadence ? cadence : max(0.1, cadence - elapsed)
    }

    /// Active CLI screens stay responsive immediately after output changes, then
    /// ease back to fewer native terminal reads once the same frame is stable.
    /// Approval, interruption and user-input states use their own faster cadence.
    public static func activeScreenInterval(unchangedReads: Int) -> TimeInterval {
        let stableReads = min(4, max(0, unchangedReads - 2))
        return 1.5 + Double(stableReads) * 0.25
    }

    /// Monitor cadence of one session. These are the former host-wide values,
    /// now applied per session: input in flight 0.35 s, manual or paused 4 s,
    /// approval, a question or a model wait 0.5 s, an unsent composer draft
    /// 2 s, interruption 2 s, active output 1.5-2.5 s and idle 3 s.
    public static func sessionInterval(priorityInput: Bool, automatic: Bool, awaitingAnswer: Bool,
                                       composerDraft: Bool = false, interrupted: Bool, active: Bool,
                                       unchangedReads: Int) -> TimeInterval {
        if priorityInput { return 0.35 }
        if !automatic { return 4 }
        if awaitingAnswer { return 0.5 }
        if composerDraft || interrupted { return 2 }
        return active ? activeScreenInterval(unchangedReads: unchangedReads) : 3
    }

    /// Sessions whose own cadence is due. A session due within a quarter of
    /// its interval (at most 0.25 s) joins this pass, so neighbouring cadences
    /// share one native read instead of waking the poller twice.
    public static func dueTargets(_ ids: [String], intervals: [String: TimeInterval],
                                  lastRead: [String: TimeInterval], now: TimeInterval) -> [String] {
        ids.filter { id in
            guard let last = lastRead[id] else { return true }
            let interval = intervals[id] ?? 3
            return now - last >= interval - min(0.25, interval / 4)
        }
    }

    package struct BatchSize {
        package private(set) var limit = 2
        private var fastReads = 0

        package init() {}

        package mutating func completed(count: Int, elapsed: TimeInterval, backgroundTerminal: Bool = false) {
            guard count > 0 else { return }
            // A covered Terminal may take most of a second per Apple event.
            // Leave room for validations and input between monitor passes.
            if elapsed > (backgroundTerminal ? 1 : 2) {
                let budget = backgroundTerminal ? 0.75 : 1.5
                limit = min(limit, max(1, Int(Double(count) * budget / elapsed)))
                fastReads = 0
            } else if elapsed <= 0.75 && count >= limit {
                fastReads += 1
                if fastReads >= 3 {
                    limit = min(8, limit * 2)
                    fastReads = 0
                }
            } else {
                fastReads = 0
            }
        }

        package mutating func timedOut(count: Int) {
            limit = max(1, min(limit, count) / 2)
            fastReads = 0
        }
    }

    /// A notification can precede the first paint. Only a recent observation
    /// for the current conversation may keep the faster cadence after that.
    /// This is a scheduling hint, never evidence for sending input.
    package static func prioritizeApproval(_ session: AgentSession, automatic: Bool, now: Date,
                                           requestedAt: Date?, observedAt: Date?, conversation: (id: String?, since: Date)?,
                                           pendingSignal: Bool = false) -> Bool {
        guard automatic, session.terminal == .terminal, session.phase != .ended, !session.pendingInTerminal else { return false }
        if session.phase == .approval { return true }
        let since = conversation?.since ?? .distantPast
        if let requestedAt, requestedAt >= since {
            // A host cooldown can outlast the paint grace. Only a live,
            // unconfirmed edge can retain priority across that gap.
            if pendingSignal && session.agent == .codex { return true }
            let grace: TimeInterval = (observedAt ?? .distantPast) < requestedAt ? 12 : 2
            if (0..<grace).contains(now.timeIntervalSince(requestedAt)) { return true }
        }
        guard session.agent == .codex, let activity = session.codexActivity, activity.observedAt >= since,
              (0..<12).contains(now.timeIntervalSince(activity.observedAt)),
              let binding = session.codexApprovalBinding, binding.threadID == activity.parent.id,
              conversation?.id.map({ $0.caseInsensitiveCompare(binding.threadID) == .orderedSame }) ?? true else { return false }
        return activity.parent.phase == .approval || activity.children.contains { $0.phase == .approval && $0.notLoaded != true }
    }

    /// A slow neighbour must not delay delivery of the waiting tab's frame.
    /// Alternate with normal batches under load, even at a batch limit of one.
    package struct MonitorRotation {
        private var servedApproval = false
        private var slowUntil: [String: TimeInterval] = [:]
        private var deferred = Set<String>()

        package init() {}

        package mutating func completed(_ ids: [String], started: TimeInterval, finished: TimeInterval,
                                        deferred missed: Set<String> = []) {
            deferred.subtract(ids)
            deferred.formUnion(missed)
            guard ids.count == 1, let id = ids.first else { return }
            let duration = finished - started
            slowUntil[id] = duration >= 1.5 ? finished + min(duration, 3) : nil
        }

        package mutating func next(_ all: [String], pending: Set<String>, approvals: Set<String>,
                                   intervals: [String: TimeInterval], lastRead: [String: TimeInterval],
                                   now: TimeInterval, limit: Int) -> [String] {
            // Avoid immediately retrying a slow, repeatedly signalled tab
            // ahead of its neighbours. Never delay the sole due target.
            if !deferred.isEmpty { deferred.formIntersection(all) }
            slowUntil = slowUntil.filter { $0.value > now && all.contains($0.key) }
            let others = all.filter { slowUntil[$0] == nil }
            let ids = !slowUntil.isEmpty && (others.contains(where: pending.contains) ||
                !dueTargets(others, intervals: intervals, lastRead: lastRead, now: now).isEmpty) ? others : all
            // A partial host response has no observation for the remaining
            // TTYs. Give each one a single independent retry in ordinary
            // rotation, never ahead of the next waiting approval slot.
            let retry = deferred
            func normal(_ pool: [String], limit: Int) -> [String] {
                if !retry.isEmpty, let id = pool.filter({ retry.contains($0) }).min(by: {
                    (lastRead[$0] ?? -.infinity, $0) < (lastRead[$1] ?? -.infinity, $1)
                }) { return [id] }
                return monitorBatch(pool, pending: pending, intervals: intervals, lastRead: lastRead, now: now, limit: limit)
            }
            let waiting = ids.filter { approvals.contains($0) }
            let ready = Set(waiting.filter { pending.contains($0) }).union(dueTargets(waiting, intervals: intervals, lastRead: lastRead, now: now))
            if let id = ready.min(by: { (lastRead[$0] ?? -.infinity, $0) < (lastRead[$1] ?? -.infinity, $1) }) {
                if servedApproval {
                    let others = normal(ids.filter { !ready.contains($0) }, limit: 1)
                    if !others.isEmpty {
                        servedApproval = false
                        return others
                    }
                }
                servedApproval = true
                return [id]
            }
            servedApproval = false
            return normal(ids, limit: limit)
        }
    }

    package static func monitorBatch(_ ids: [String], pending: Set<String>, intervals: [String: TimeInterval],
                                     lastRead: [String: TimeInterval], now: TimeInterval, limit: Int) -> [String] {
        let due = pending.union(dueTargets(ids, intervals: intervals, lastRead: lastRead, now: now))
        let candidates = ids.filter { due.contains($0) }
        guard candidates.count > limit else { return candidates }
        func deadline(_ id: String) -> TimeInterval {
            guard let previous = lastRead[id] else { return -.infinity }
            let regular = previous + (intervals[id] ?? 3)
            return pending.contains(id) ? min(regular, now - 4) : regular
        }
        return Array(candidates.sorted {
            (deadline($0), lastRead[$0] ?? -.infinity, $0) < (deadline($1), lastRead[$1] ?? -.infinity, $1)
        }.prefix(limit))
    }

    /// Time until the next session becomes due, kept between 0.1 and 8 s.
    public static func nextReadDelay(_ ids: [String], intervals: [String: TimeInterval],
                                     lastRead: [String: TimeInterval], now: TimeInterval) -> TimeInterval {
        let next = ids.map { id -> TimeInterval in
            guard let last = lastRead[id] else { return 0 }
            return last + (intervals[id] ?? 3) - now
        }.min() ?? 8
        return min(8, max(0.1, next))
    }
}
