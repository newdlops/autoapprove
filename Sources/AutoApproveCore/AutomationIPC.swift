import Foundation
import AppKit
import Carbon

private final class IPCWorkers: @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let condition = NSCondition()
        var jobs: [() -> Void] = []
        var stopping = false
        func loop() {
            while true {
                condition.lock()
                while jobs.isEmpty && !stopping { condition.wait() }
                if stopping && jobs.isEmpty { condition.unlock(); return }
                let job = jobs.removeFirst()
                condition.unlock()
                autoreleasepool(invoking:job)
            }
        }
    }
    private let state = State()
    private var count = 0
    func submit(_ job:@escaping () -> Void) {
        state.condition.lock()
        state.jobs.append(job)
        if count < 2 {
            count += 1
            Thread.detachNewThread { [state] in state.loop() }
        }
        state.condition.signal()
        state.condition.unlock()
    }
    deinit {
        state.condition.lock()
        state.stopping = true
        state.condition.broadcast()
        state.condition.unlock()
    }
}

package final class AutomationIPC: @unchecked Sendable {
    package enum Failure: LocalizedError {
        case busy, timeout, open, invalidated
        package var errorDescription: String? {
            switch self {
            case .busy: return "터미널 자동화가 사용 중입니다. 잠시 후 다시 확인해주세요."
            case .timeout: return "터미널 응답이 제한 시간 안에 도착하지 않았습니다."
            case .open: return "터미널 연결이 응답을 기다리고 있습니다."
            case .invalidated: return "자동화 대상 또는 요청 상태가 변경되었습니다."
            }
        }
    }
    package struct InputNotStarted: LocalizedError {
        package let reason: Failure
        package var errorDescription: String? { reason.errorDescription }
        package init(_ reason: Failure) { self.reason = reason }
    }

    package struct ReadNotStarted: LocalizedError {
        package let reason: Failure
        package var errorDescription: String? { reason.errorDescription }
        package init(_ reason: Failure) { self.reason = reason }
    }
    package static let monitorBudget: TimeInterval = 5
    package static let approvalWait = monitorBudget + 1
    package enum Purpose: String { case monitor, validation, input, recovery }
    package struct Activity: Codable, Sendable {
        package var admitted = 0, rejected = 0, timeouts = 0
        package var p50MS = 0.0, p95MS = 0.0, p99MS = 0.0
    }
    package struct Metrics: Codable, Sendable {
        package var byHost: [String: [String: Activity]] = [:]
        package var inFlight = 0
        var peak = 0, rejected = 0, timeouts = 0, cancelled = 0
        package var late = 0
        var admitted = 0, permissions = 0, permissionHits = 0, permissionJoined = 0
        var activeHosts: [String] = [], openHosts: [String] = []
        var p50MS: Double = 0, p95MS: Double = 0, p99MS: Double = 0
    }
    private class Flight {
        let id = UUID()
        let start = ProcessInfo.processInfo.systemUptime
        let deadline: TimeInterval
        var failed: Failure?
        var purpose = Purpose.validation
        var readOnly = false
        init(_ budget: TimeInterval) { deadline = start + budget }
    }
    private final class ResultFlight<Value>: Flight, @unchecked Sendable {
        let finished = DispatchGroup()
        var result: Result<Value, Error>?
        init(budget: TimeInterval) { super.init(budget); finished.enter() }
    }
    package static let shared = AutomationIPC(healthProbe: { try HostAutomationPermission.countWindows($0) })
    private let changes = RemoteTerminalChangeSignal()
    private let workers = IPCWorkers()
    private let threadKey = UUID().uuidString
    private let lock = NSLock()
    private var active: [String:Flight] = [:]
    private var waiters: [String:[UUID]] = [:]
    private struct Recovery {
        let delay: TimeInterval
        let retryAt: TimeInterval
    }
    private var reopen: [String:Recovery] = [:]
    private var metrics = Metrics()
    private var durations: [Double] = []
    private var durationsByHost: [String: [String: [Double]]] = [:]
    private func record(_ key: WritableKeyPath<Activity, Int>, host: String, purpose: Purpose) {
        metrics.byHost[host, default: [:]][purpose.rawValue, default: Activity()][keyPath: key] += 1
    }
    private func reject(_ host:String, purpose:Purpose) {
        metrics.rejected += 1
        record(\.rejected, host:host, purpose:purpose)
    }
    private static func append(_ duration: Double, to samples: inout [Double]) {
        if samples.count == 256 { samples.removeFirst() }
        samples.append(duration)
    }
    private let cooldown: TimeInterval
    private struct PermissionKey: Hashable {
        let host: String
        let target: String
    }
    private let permissionQueue = DispatchQueue(label: "AutoApprove.automation-permission", qos: .userInitiated)
    private let permissionChanges = RemoteTerminalChangeSignal()
    private var permissions: [PermissionKey: (status: OSStatus, until: TimeInterval)] = [:]
    private var probes: [PermissionKey: ResultFlight<OSStatus>] = [:]
    private let healthProbe: (@Sendable (String) throws -> Void)?
    package init(cooldown: TimeInterval = 15, healthProbe: (@Sendable (String) throws -> Void)? = nil) {
        self.cooldown = cooldown
        self.healthProbe = healthProbe
    }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private func deferRecovery(_ host: String, readOnly: Bool) {
        let delay = readOnly ? min(cooldown, reopen[host].map { $0.delay * 2 } ?? 1) : cooldown
        reopen[host] = Recovery(delay: delay, retryAt: now + delay)
    }
    private func expire(_ host:String, _ flight: Flight, _ reason: Failure) {
        guard active[host] === flight, flight.failed == nil else { return }
        flight.failed = reason
        changes.notify()
        if reason == .timeout { deferRecovery(host, readOnly:flight.readOnly) }
        if reason == .timeout { metrics.timeouts += 1; record(\.timeouts, host:host, purpose:flight.purpose) } else { metrics.cancelled += 1 }
    }
    private func reserve<T>(_ host:String, readOnly:Bool, budget:TimeInterval, ticket:UUID? = nil, purpose requested:Purpose? = nil, requestedAt:TimeInterval? = nil, body:@escaping () throws -> T) throws -> ResultFlight<T> {
        let purpose = requested ?? (readOnly ? .validation : .input)
        if let current = active[host], now >= current.deadline { expire(host,current,.timeout) }
        if let time = reopen[host]?.retryAt, !readOnly || now < time || active[host] != nil { throw Failure.open }
        guard active.count < 2, active[host] == nil,
              waiters[host]?.first == nil || waiters[host]?.first == ticket else { throw Failure.busy }
        let flight = ResultFlight<T>(budget:budget)
        flight.readOnly = readOnly
        flight.purpose = purpose
        record(\.admitted, host:host, purpose:purpose)
        active[host] = flight
        metrics.admitted += 1
        metrics.peak = max(metrics.peak,active.count)
        workers.submit { [self] in
            Thread.current.threadDictionary[threadKey] = flight
            defer { Thread.current.threadDictionary.removeObject(forKey:threadKey) }
            Thread.current.name = "AutoApprove IPC " + host
            let result: Result<T,Error> = autoreleasepool {
                Result {
                    try lock.withLock {
                        if now >= flight.deadline { expire(host,flight,.timeout) }
                        if let failure = flight.failed { throw failure }
                    }
                    return try body()
                }
            }
            lock.withLock {
                if case .failure(let error) = result,
                   error is TerminalAdapterError || [-1743, -1744].contains((error as NSError).code) {
                    invalidatePermissionsLocked(host)
                }
                if now >= flight.deadline { expire(host,flight,.timeout) }
                if let failure = flight.failed {
                    flight.result = .failure(failure); metrics.late += 1
                    if failure == .invalidated && now >= flight.deadline {
                        deferRecovery(host, readOnly:flight.readOnly)
                        metrics.timeouts += 1
                        record(\.timeouts, host:host, purpose:flight.purpose)
                    }
                }
                else {
                    flight.result = result
                    switch result {
                    case .success: reopen.removeValue(forKey:host)
                    case .failure(let error):
                        let timedOut = flight.readOnly ? TerminalAppleEvents.isTransientReadFailure(error) : (error as NSError).code == -1712
                        if timedOut {
                            metrics.timeouts += 1
                            record(\.timeouts, host:host, purpose:flight.purpose)
                        }
                        if timedOut || reopen[host] != nil {
                            deferRecovery(host, readOnly: flight.readOnly)
                        }
                    }
                }
                let elapsed = (now - (requestedAt ?? flight.start)) * 1000
                Self.append(elapsed, to: &durations)
                Self.append(elapsed, to: &durationsByHost[host, default: [:]][purpose.rawValue, default: []])
                active.removeValue(forKey:host)
                flight.finished.leave()
                changes.notify()
            }
        }
        return flight
    }
    private func wait<T>(_ flight:ResultFlight<T>, host:String) throws -> T {
        while true {
            if let result = lock.withLock({ () -> Result<T,Error>? in
                if Task.isCancelled { expire(host,flight,.invalidated) }
                if now >= flight.deadline { expire(host,flight,.timeout) }
                if let failure = flight.failed { return .failure(failure) }
                return flight.result
            }) { return try result.get() }
            _ = flight.finished.wait(timeout:.now() + min(0.025,max(0,flight.deadline-now)))
        }
    }
    package func run<T>(host:String,readOnly:Bool,budget:TimeInterval,admissionWait:TimeInterval = 0,body:@escaping () throws -> T) throws -> T {
        try Task.checkCancellation()
        if let parent = Thread.current.threadDictionary[threadKey] as? Flight {
            try lock.withLock {
                guard active[host] === parent, readOnly || !parent.readOnly else { throw Failure.busy }
                if now >= parent.deadline { expire(host,parent,.timeout) }
                if let failure = parent.failed { throw failure }
            }
            let end = min(parent.deadline,now+budget)
            let result = Result { try body() }
            try lock.withLock {
                if now >= end { expire(host,parent,.timeout) }
                if case .failure(let error) = result, (error as NSError).code == -1712 { expire(host,parent,.timeout) }
                if let failure = parent.failed { throw failure }
            }
            return try result.get()
        }
        guard !Thread.isMainThread || Bundle.main.bundleIdentifier != "local.autoapprove.mac" else { throw Failure.busy }
        let flight = try acquire(host,readOnly:readOnly,budget:budget,admissionWait:admissionWait,body:body)
        return try wait(flight,host:host)
    }
    package func runInput<T>(host:String,budget:TimeInterval,admissionWait:TimeInterval = 0,body:@escaping () throws -> T) throws -> T {
        try Task.checkCancellation()
        if let parent = Thread.current.threadDictionary[threadKey] as? Flight {
            guard lock.withLock({ active[host] === parent && !parent.readOnly }) else {throw InputNotStarted(.busy)}
            return try run(host:host,readOnly:false,budget:budget,body:body)
        }
        guard !Thread.isMainThread || Bundle.main.bundleIdentifier != "local.autoapprove.mac" else {throw InputNotStarted(.busy)}
        let flight: ResultFlight<T>
        do {
            flight = try acquire(host,readOnly:false,budget:budget,admissionWait:admissionWait,body:body)
        } catch let reason as Failure {
            throw InputNotStarted(reason)
        }
        return try wait(flight,host:host)
    }

    private struct Admission {
        let start = ProcessInfo.processInfo.systemUptime
        let ticket = UUID()
        let until: TimeInterval
        var queued = false
    }

    private enum AdmissionResult<Value> {
        case granted(ResultFlight<Value>)
        case probe(ResultFlight<Void>)
        case waiting
    }

    private func attempt<T>(_ host:String, readOnly:Bool, budget:TimeInterval, admission:inout Admission, purpose:Purpose,
                            body:@escaping () throws -> T) throws -> AdmissionResult<T> {
        try lock.withLock {
            do {
                if admission.queued {
                    guard waiters[host]?.contains(admission.ticket) == true else { throw Failure.invalidated }
                    guard now < admission.until else { throw Failure.busy }
                }
                do {
                    if !readOnly, let healthProbe, let recovery = reopen[host], now >= recovery.retryAt {
                        // The probe is a separate read. Even if it returns late the input closure
                        // has never been given to a worker and remains safe to retry.
                        return .probe(try reserve(host, readOnly:true, budget:2, ticket:admission.ticket, purpose:.recovery) { try healthProbe(host) })
                    }
                    return .granted(try reserve(host, readOnly:readOnly, budget:budget, ticket:admission.ticket,
                        purpose:purpose, requestedAt:admission.start, body:body))
                } catch Failure.busy where now < admission.until {
                    if !admission.queued {
                        guard (waiters[host]?.count ?? 0) < 16 else { throw Failure.busy }
                        waiters[host,default:[]].append(admission.ticket)
                        admission.queued = true
                    }
                    return .waiting
                }
            } catch {
                reject(host,purpose:purpose)
                throw error
            }
        }
    }

    private func release(_ admission:Admission, host:String) {
        guard admission.queued else { return }
        lock.withLock {
            waiters[host]?.removeAll { $0 == admission.ticket }
            if waiters[host]?.isEmpty == true { waiters.removeValue(forKey:host) }
            changes.notify()
        }
    }

    private func acquire<T>(_ host:String, readOnly:Bool, budget:TimeInterval, admissionWait:TimeInterval,
                            body:@escaping () throws -> T) throws -> ResultFlight<T> {
        var admission = Admission(until:now + admissionWait)
        defer { release(admission,host:host) }
        let wake = DispatchSemaphore(value: 0)
        let registration = admissionWait > 0 ? changes.add { wake.signal() } : nil
        defer { if let registration { changes.remove(registration) } }
        while true {
            try Task.checkCancellation()
            switch try attempt(host,readOnly:readOnly,budget:budget,admission:&admission,purpose:readOnly ? .validation : .input,body:body) {
            case .granted(let flight): return flight
            case .probe(let flight):
                do { _ = try wait(flight,host:host) } catch { lock.withLock { reject(host,purpose:.input) }; throw Failure.open }
            case .waiting:
                let remaining = max(0, admission.until - now)
                // A synchronous caller inside a Swift task has no cancellation handler.
                let interval = withUnsafeCurrentTask { $0 == nil ? remaining : min(remaining, 0.02) }
                _ = wake.wait(timeout: .now() + interval)
            }
        }
    }

    private func acquireAsync<T>(host:String, budget:TimeInterval, admissionWait:TimeInterval, purpose:Purpose,
                                 body:@escaping () throws -> T) async throws -> ResultFlight<T> {
        let readOnly = purpose != .input
        let deadline = now + budget
        var admission = Admission(until:now + (readOnly ? min(budget,admissionWait) : admissionWait))
        defer { release(admission,host:host) }
        let observation = changes.observe(initiallyPending: false)
        while true {
            try Task.checkCancellation()
            switch try attempt(host,readOnly:readOnly,budget:readOnly ? deadline-now : budget,admission:&admission,purpose:purpose,body:body) {
            case .granted(let flight): return flight
            case .probe(let flight):
                do { try await waitAsync(flight,host:host) }
                catch is CancellationError { throw CancellationError() }
                catch { lock.withLock { reject(host,purpose:.input) }; throw Failure.open }
            case .waiting: await observation.waitForChange(timeout: max(0, admission.until - now))
            }
        }
    }

    package func read<T>(host:String,budget:TimeInterval = monitorBudget,waitForSlot:Bool = false,purpose:Purpose = .validation,body:@escaping () throws -> T) async throws -> T {
        let flight: ResultFlight<T>
        do { flight = try await acquireAsync(host:host,budget:budget,admissionWait:waitForSlot ? 0.8 : 0,purpose:purpose,body:body) }
        catch let reason as Failure { throw ReadNotStarted(reason) }
        return try await waitAsync(flight,host:host)
    }

    package func input<T>(host:String,budget:TimeInterval,admissionWait:TimeInterval = approvalWait,body:@escaping () throws -> T) async throws -> T {
        let flight: ResultFlight<T>
        do { flight = try await acquireAsync(host:host,budget:budget,admissionWait:admissionWait,purpose:.input,body:body) }
        catch let reason as Failure { throw InputNotStarted(reason) }
        catch is CancellationError { throw InputNotStarted(.invalidated) }
        return try await waitAsync(flight,host:host)
    }

    private func waitAsync<T>(_ flight:ResultFlight<T>,host:String) async throws -> T {
        let observation = changes.observe(initiallyPending: false)
        do {
            while true {
                try Task.checkCancellation()
                if let result = lock.withLock({ () -> Result<T,Error>? in
                    if now >= flight.deadline { expire(host,flight,.timeout) }
                    if let failure = flight.failed { return .failure(failure) }
                    return flight.result
                }) { return try result.get() }
                await observation.waitForChange(timeout: max(0, flight.deadline - now))
            }
        } catch is CancellationError {
            lock.withLock { expire(host,flight,.invalidated) }
            throw CancellationError()
        }
    }

    fileprivate func observePermissions() -> RemoteTerminalObservation { permissionChanges.observe(initiallyPending: false) }

    package func cooldownRemaining(_ host: String) -> TimeInterval {
        lock.withLock { max(0, (reopen[host]?.retryAt ?? 0) - now) }
    }

    func readRetryDelay(_ host: String) -> TimeInterval { max(0.25,cooldownRemaining(host)) }

    func blocksWrites(_ host:String) -> Bool {
        lock.withLock {
            if let flight = active[host], now >= flight.deadline { expire(host,flight,.timeout) }
            guard let recovery = reopen[host] else { return false }
            return now < recovery.retryAt || active[host] != nil || healthProbe == nil
        }
    }
    package func permission(host:String,key:String,cacheOnly:Bool,query:@escaping () -> OSStatus) throws -> OSStatus? {
        try Task.checkCancellation()
        let target = PermissionKey(host: host, target: key)
        lock.lock()
        if let cached = permissions[target], now < cached.until {
            metrics.permissionHits += 1
            lock.unlock()
            return cached.status
        }
        let flight: ResultFlight<OSStatus>
        if let existing = probes[target] {
            guard now < existing.deadline else {
                lock.unlock()
                throw Failure.timeout
            }
            metrics.permissionJoined += 1
            flight = existing
        } else {
            flight = ResultFlight(budget: 2)
            probes[target] = flight
            metrics.permissions += 1
            permissionQueue.async { [self] in
                // A TCC call itself cannot be cancelled. A revoked or expired
                // queued probe must never run or publish an old grant.
                let canStart = lock.withLock { probes[target] === flight && now < flight.deadline }
                let status = canStart ? query() : nil
                lock.withLock {
                    guard probes[target] === flight else { return }
                    probes.removeValue(forKey: target)
                    if let status, now < flight.deadline {
                        permissions = permissions.filter { $0.value.until > now }
                        permissions[target] = (status, now + 5)
                        flight.result = .success(status)
                    } else {
                        flight.result = .failure(Failure.timeout)
                    }
                    flight.finished.leave()
                    permissionChanges.notify()
                }
            }
        }
        lock.unlock()
        if cacheOnly { return nil }
        guard flight.finished.wait(timeout: .now() + max(0, flight.deadline - now)) == .success else { throw Failure.timeout }
        try Task.checkCancellation()
        return try lock.withLock {
            let status = try flight.result?.get()
            guard let current = permissions[target], current.until > now, current.status == status else { throw Failure.invalidated }
            return current.status
        }
    }

    private func invalidatePermissionsLocked(_ host: String) {
        permissions = permissions.filter { $0.key.host != host }
        for (key, flight) in probes where key.host == host {
            probes.removeValue(forKey: key)
            flight.result = .failure(Failure.invalidated)
            flight.finished.leave()
        }
        permissionChanges.notify()
    }

    private var inputEpochs: [String: UInt64] = [:]
    func inputEpoch(_ host: String) -> UInt64 { lock.withLock { inputEpochs[host, default: 0] } }

    package func invalidate(_ host:String) {
        lock.withLock {
            inputEpochs[host, default: 0] &+= 1
            invalidatePermissionsLocked(host)
            waiters.removeValue(forKey:host)
            changes.notify()
            if let flight = active[host] { expire(host,flight,.invalidated) }
        }
    }
    func revokePermission(_ host:String) { lock.withLock { invalidatePermissionsLocked(host) } }
    package func snapshot() -> Metrics {
        lock.withLock {
            for (host,flight) in active where now >= flight.deadline { expire(host,flight,.timeout) }
            var result = metrics
            result.activeHosts = active.keys.sorted(); result.inFlight = active.count; result.openHosts = reopen.keys.sorted()
            func percentiles(_ values: [Double]) -> (Double, Double, Double) {
                let sorted = values.sorted()
                guard !sorted.isEmpty else { return (0, 0, 0) }
                func value(_ p: Double) -> Double { sorted[Int(ceil(Double(sorted.count)*p))-1] }
                return (value(0.50), value(0.95), value(0.99))
            }
            (result.p50MS, result.p95MS, result.p99MS) = percentiles(durations)
            for (host, stages) in metrics.byHost {
                var total = Activity()
                let samplesByStage = durationsByHost[host] ?? [:]
                for (purpose, var activity) in stages {
                    (activity.p50MS, activity.p95MS, activity.p99MS) = percentiles(samplesByStage[purpose] ?? [])
                    result.byHost[host]?[purpose] = activity
                    total.admitted += activity.admitted
                    total.timeouts += activity.timeouts
                    total.rejected += activity.rejected
                }
                (total.p50MS, total.p95MS, total.p99MS) = percentiles(samplesByStage.values.flatMap { $0 })
                result.byHost[host]?["all"] = total
            }
            return result
        }
    }
}

enum HostAutomationPermission {
    /// A single non-interactive Apple event proves the original host can reply again.
    /// Permission status alone can be answered by TCC while the terminal is stalled.
    static func countWindows(_ name:String) throws {
        guard let host = ScreenHost.allCases.first(where: { $0.title == name }),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier:host.bundleID).first,
              !app.isTerminated else { throw AutomationIPC.Failure.open }
        let event = NSAppleEventDescriptor(eventClass:kAECoreSuite,eventID:kAECountElements,targetDescriptor:.init(processIdentifier:app.processIdentifier),returnID:-1,transactionID:0)
        event.setParam(.null(),forKeyword:keyDirectObject)
        event.setParam(.init(typeCode:UInt32(cWindow)),forKeyword:UInt32(keyAEObjectClass))
        let options = NSAppleEventDescriptor.SendOptions(rawValue:UInt(kAEDoNotPromptForUserConsent))
        let reply = try event.sendEvent(options:[.waitForReply,.neverInteract,options],timeout:1.5)
        let status = reply.paramDescriptor(forKeyword:keyErrorNumber)?.int32Value ?? 0
        guard status == 0 else { throw NSError(domain:NSOSStatusErrorDomain,code:Int(status)) }
        guard !app.isTerminated, let count = reply.paramDescriptor(forKeyword:keyDirectObject), count.coerce(toDescriptorType:typeSInt32) != nil, count.int32Value >= 0 else { throw AutomationIPC.Failure.open }
    }

    static func check(_ host:ScreenHost) async throws -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:host.bundleID).first else { return false }
        return try await check(gate: .shared) {
            try status(host, application: app, eventClass: typeWildCard, eventID: typeWildCard, cacheOnly: true)
        }
    }
    static func check(gate: AutomationIPC, probe: () throws -> OSStatus?) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        let observation = gate.observePermissions()
        repeat {
            try Task.checkCancellation()
            if let status = try probe() {
                if status == noErr { return true }
                if [errAEEventNotPermitted,errAEEventWouldRequireUserConsent].contains(Int(status)) { return false }
                throw NSError(domain:NSOSStatusErrorDomain,code:Int(status))
            }
            await observation.waitForChange(timeout: max(0, deadline - ProcessInfo.processInfo.systemUptime))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw AutomationIPC.Failure.timeout
    }
    static func request(_ host:ScreenHost) throws {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:host.bundleID).first else { return }
        let status = try AutomationIPC.shared.run(host:host.title,readOnly:false,budget:45) {
            guard !app.isTerminated else { throw AutomationIPC.Failure.invalidated }
            let target = NSAppleEventDescriptor(processIdentifier:app.processIdentifier)
            return AEDeterminePermissionToAutomateTarget(target.aeDesc,typeWildCard,typeWildCard,true)
        }
        AutomationIPC.shared.revokePermission(host.title)
        guard status == noErr else { throw TerminalAdapterError.automationDenied(host.title) }
    }

    static func status(_ host:ScreenHost, application:NSRunningApplication, eventClass:AEEventClass, eventID:AEEventID, cacheOnly:Bool) throws -> OSStatus? {
        let pid = application.processIdentifier
        guard pid > 0, !application.isTerminated else { throw AutomationIPC.Failure.invalidated }
        let key = "\(pid):\(application.launchDate?.timeIntervalSince1970 ?? 0):\(eventClass):\(eventID)"
        return try AutomationIPC.shared.permission(host:host.title,key:key,cacheOnly:cacheOnly) {
            guard !application.isTerminated else { return OSStatus(procNotFound) }
            let target = NSAppleEventDescriptor(processIdentifier:pid)
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc,eventClass,eventID,false)
            return application.isTerminated ? OSStatus(procNotFound) : status
        }
    }
}
