import Foundation

/// A confirmed tab and command delivery are independent. In particular, a tab
/// can be kept for a retry only when the command provably did not start.
package struct TerminalProfileLaunchFailure: LocalizedError {
    package enum Tab: Equatable {
        case unchanged, located(String), unknown, unconfirmedWindow
    }
    package enum Command {
        case notSent, uncertain, delivered
    }
    let command: Command
    package let tab: Tab
    let message: String
    var missingConversationID: String?
    package var errorDescription: String? { message }

    package init(_ command: Command, _ tab: Tab, _ message: String) {
        self.command = command
        self.tab = tab
        self.message = message
    }

    /// External launch adapters predating the typed receipt still speak HTTP.
    init(_ error: Error) {
        if let known = error as? Self { self = known; return }
        let details = (error as? RemoteHTTPError)?.diagnostics
        let notSent = details?["delivery"] == "not_started" || details?["command_delivery"] == "not_started"
        self.init(notSent ? .notSent : .uncertain, details?["tab_creation"] == "unknown" ? .unknown : .unchanged, error.localizedDescription)
    }
}

package enum TerminalProfileLaunchObservation {
    package static let timeout: TimeInterval = 30
    static let interval: TimeInterval = 0.25
    static let stableCLI: TimeInterval = 1.5

    enum AddressChanged: Error { case directory }

    // Keep the restore pending while another automation owns the host. Only retry inputs
    // rejected before admission. An admitted mutation with a lost reply is never replayed.
    static func input<Value>(host: String, budget: TimeInterval, body: @escaping () throws -> Value) throws -> Value {
        try awaitAvailability {
            do { return try AutomationIPC.shared.runInput(host: host, budget: budget, admissionWait: 5, body: body) }
            catch let error as AutomationIPC.InputNotStarted where error.reason == .busy || error.reason == .open { return nil }
        }
    }

    static func read<Value>(_ body: () throws -> Value) throws -> Value {
        try awaitAvailability {
            do { return try body() }
            catch let error as AutomationIPC.Failure where error == .busy || error == .open { return nil }
        }
    }

    private static func awaitAvailability<Value>(_ attempt: () throws -> Value?) throws -> Value {
        var delay = 0.25
        while true {
            try Task.checkCancellation()
            if let value = try attempt() { return value }
            Thread.sleep(forTimeInterval: delay)
            delay = min(1, 2 * delay)
        }
    }

    static func shellReady(_ tty: String, requiredDirectory: String?) throws -> Bool {
        let records = try NativeProcessReader.terminalRecords(tty: tty, including: 0)
        guard let shell = SessionExitRecovery.foregroundShell(in: records, tty: String(tty.dropFirst(5))) else { return false }
        if let requiredDirectory, !TerminalProfileSlots.sameDirectory(ProcessDiscovery.cwd(pid: shell.pid), requiredDirectory) {
            throw AddressChanged.directory
        }
        return true
    }

    static func wait<Value>(timeout: TimeInterval = timeout, message: String,
                            read: () throws -> Value?) throws -> Value {
        try TerminalProfileReadiness.wait(timeout: timeout, message: message,
            interval: interval, read: read)
    }

    /// Poll the kernel until a foreground shell is ready. Only the final
    /// guarded submission uses an Apple event. A slow interactive startup
    /// gets at most 18 script submissions in 30 seconds (no event while a
    /// foreground startup job such as sleep is still running).
    package static func sendWhenReady(clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                      pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                                      waitingReason: () -> String? = { nil },
                                      shellReady: () throws -> Bool, submit: () throws -> Bool) throws {
        var nextProbe = 0.0, delay = interval
        let _: Bool = try TerminalProfileReadiness.wait(timeout: timeout, message: waitingReason() ?? "대상 탭에서 빈 셸의 준비를 확인하지 못했습니다.",
            clock: clock, pause: pause, interval: interval) {
            let now = clock()
            guard now >= nextProbe, try shellReady() else { return nil }
            if try submit() { return true }
            nextProbe = now + delay
            delay = min(2, delay * 2)
            return nil
        }
    }

    /// The command file was consumed by this tty. Confirm that the expected
    /// foreground CLI is still alive after startup (an invalid resume can exit immediately).
    static func confirmCLI(_ entry: TerminalProfileEntry, tty: String) throws {
        try confirmCLI(entry, tty: tty, records: { try NativeProcessReader.terminalRecords(tty: $0, including: 0) })
    }

    package static func confirmCLI(_ entry: TerminalProfileEntry, tty: String, timeout: TimeInterval = timeout,
                           clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                           pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                           records: (String) throws -> [ProcessRecord]) throws {
        var observed: (key: String, since: TimeInterval)?
        let device = String(tty.dropFirst(5))
        let _: Bool = try TerminalProfileReadiness.wait(timeout: timeout,
            message: "명령을 전달했지만 원래 탭에서 \(entry.agent) 실행을 확인하지 못했습니다.",
            clock: clock, pause: pause, interval: interval) {
            let current = try records(tty)
            let matches = current.filter { $0.tty == device && $0.isForeground && $0.agent?.rawValue == entry.agent }
            guard let process = matches.first, matches.count == 1 else {
                if observed != nil && SessionExitRecovery.foregroundShell(in: current, tty: device) != nil {
                    throw AppError.message("\(entry.agent)가 실행 직후 종료됐습니다. 원래 탭의 대화 ID와 오류를 확인해주세요.")
                }
                observed = nil
                return nil
            }
            if observed?.key != process.key { observed = (process.key, clock()) }
            return observed.map { clock() - $0.since >= stableCLI } == true ? true : nil
        }
    }
}
