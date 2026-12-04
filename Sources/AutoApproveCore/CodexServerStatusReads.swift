import Foundation

/// Diagnostic callers can finish while an old external command is still unwinding.
/// Retaining its slot until the command returns bounds both processes and retries.
package actor CodexServerStatusReads {
    private final class Flight {
        let witnesses: [ProcessRecord]
        var task: Task<Void, Never>?
        var result: CodexManagedServerStatus?
        var waiters = 0

        init(witnesses: [ProcessRecord]) { self.witnesses = witnesses }
    }

    private var active: [String: Flight] = [:]
    private let changed = RemoteTerminalChangeSignal()
    package init() {}

    package func collect(homes: [String], records: [ProcessRecord], services: CodexManagedServerServices,
                         budget: TimeInterval = 1.8) async -> [String: CodexManagedServerStatus] {
        let unavailable = CodexManagedServerStatus(phase: .unavailable, detail: "서버 상태 조회 시간이 지났습니다.")
        let requested = Array(homes.prefix(8))
        let witnesses = records.filter { $0.agent == .codex }
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        let signal = changed.observe(initiallyPending: false)
        var joined: [String: Flight] = [:]
        var results: [String: CodexManagedServerStatus] = [:]
        for home in requested where joined[home] == nil {
            let flight: Flight
            if let current = active[home] {
                guard current.witnesses == witnesses, current.task?.isCancelled == false else { continue }
                flight = current
            } else {
                guard active.count < 8, !Task.isCancelled else { continue }
                flight = Flight(witnesses: witnesses)
                active[home] = flight
                flight.task = Task {
                    do { flight.result = try await services.diagnose(home, records) }
                    catch { flight.result = .init(phase: .unavailable, detail: "서버 상태 조회를 완료하지 못했습니다.") }
                    flight.task = nil
                    active.removeValue(forKey: home)
                    changed.notify()
                }
            }
            flight.waiters += 1
            joined[home] = flight
        }
        defer {
            for flight in joined.values {
                flight.waiters -= 1
                if flight.waiters == 0 { flight.task?.cancel() }
            }
        }
        while !Task.isCancelled {
            results = joined.compactMapValues(\.result)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if results.count == joined.count || remaining <= 0 { break }
            await signal.waitForChange(timeout: remaining)
        }
        for home in requested where results[home] == nil { results[home] = unavailable }
        return results
    }
}
