import Foundation

/// Read-only inspection often encounters the same executable in several homes.
/// Share the computation, never an error or a server/socket attestation.
final class CodexInspectionCache<Key: Hashable, Value>: @unchecked Sendable {
    private final class Flight {
        let done = DispatchGroup()
        var result: Result<Value, Error>?
        init() { done.enter() }
    }
    private let lock = NSLock()
    private let ttl: TimeInterval
    private var values: [Key: (value: Value, until: TimeInterval)] = [:]
    private var flights: [Key: Flight] = [:]

    init(ttl: TimeInterval = 60) { self.ttl = ttl }

    func get(_ key: Key, read: () throws -> Value) throws -> Value {
        try Task.checkCancellation()
        lock.lock()
        if let cached = values[key], cached.until > ProcessInfo.processInfo.systemUptime {
            lock.unlock()
            return cached.value
        }
        if let flight = flights[key] {
            lock.unlock()
            while flight.done.wait(timeout: .now() + 0.1) == .timedOut { try Task.checkCancellation() }
            try Task.checkCancellation()
            return try lock.withLock { try flight.result!.get() }
        }
        let flight = Flight()
        flights[key] = flight
        lock.unlock()

        let result = Result { try read() }
        lock.withLock {
            flight.result = result
            if flights[key] === flight {
                flights.removeValue(forKey: key)
                if case .success(let value) = result {
                    if values.count >= 128 { values.removeAll(keepingCapacity: true) }
                    values[key] = (value, ProcessInfo.processInfo.systemUptime + ttl)
                }
            }
            flight.done.leave()
        }
        return try result.get()
    }

    func invalidate(where matches: (Key) -> Bool) {
        lock.withLock {
            values = values.filter { !matches($0.key) }
            flights = flights.filter { !matches($0.key) }
        }
    }
}
