import Foundation
import CoreGraphics
import AppKit
import TerminalInputSupport

public struct TerminalScreen: Codable {
    public var tty: String
    public var contents: String
    public var title: String?
    public var appearance: TerminalAppearance?
    public var cursor: TerminalCursor?
    public var display: TerminalTextSnapshot?
    public init(tty: String, contents: String, title: String? = nil, appearance: TerminalAppearance? = nil, cursor: TerminalCursor? = nil,
                display: TerminalTextSnapshot? = nil) {
        self.tty = tty; self.contents = contents; self.title = title; self.appearance = appearance; self.cursor = cursor
        self.display = display
    }
}

public struct TerminalReadFailure: Codable {
    public var tty: String?
    public var message: String
}

public struct TerminalSnapshot: Codable {
    public var screens: [TerminalScreen]
    public var failures: [TerminalReadFailure]
    public init(screens: [TerminalScreen] = [], failures: [TerminalReadFailure] = []) { self.screens = screens; self.failures = failures }
}

/// One observation flight. The caller can take a snapshot at its IPC deadline
/// even when the worker is still unwinding a later Apple event.
final class MonitorReadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var byTTY: [String: TerminalScreen] = [:]
    private var received: [String: TimeInterval] = [:]
    private var admitted: TimeInterval?
    private var returned: TimeInterval?
    let selected = ProcessInfo.processInfo.systemUptime
    let responsive: Bool
    @MainActor var deferredIDs = Set<String>()

    init(responsive: Bool = false) { self.responsive = responsive }

    func begin() { lock.withLock { admitted = ProcessInfo.processInfo.systemUptime } }
    func finish() { lock.withLock { returned = ProcessInfo.processInfo.systemUptime } }
    func timing(_ tty: String) -> (admitted: TimeInterval?, received: TimeInterval?) {
        lock.withLock { (admitted, received[tty] ?? returned) }
    }

    func record(_ screen: TerminalScreen) {
        lock.withLock {
            byTTY[screen.tty] = screen
            received[screen.tty] = ProcessInfo.processInfo.systemUptime
        }
    }
    func snapshot() -> [TerminalScreen] { lock.withLock { Array(byTTY.values) } }
}

package final class TerminalApprovalPermit: @unchecked Sendable {
    package let path: String
    private let lock = NSLock()
    private var revoked = false

    package init() throws {
        path = FileManager.default.temporaryDirectory.appendingPathComponent("aa-approval-" + UUID().uuidString).path
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
    }

    /// Only this process and the final host write may consume the file.
    /// Keep proof when a cancellation handler wins before the awaiting task resumes.
    @discardableResult
    package func revoke() -> Bool {
        lock.withLock {
            if !revoked { revoked = unlink(path) == 0 }
            return revoked
        }
    }

    deinit {
        _ = revoke()
    }
}

public enum TerminalAdapterError: LocalizedError, Equatable {
    case permissionDenied
    case automationDenied(String)
    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Terminal 자동화 권한이 필요합니다. 시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 AutoApprove를 허용한 후 다시 연결해주세요."
        case .automationDenied(let app):
            return "\(app) 자동화 권한이 필요합니다. 시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 AutoApprove의 \(app) 항목을 허용한 후 다시 연결해주세요."
        }
    }
}

/// Thread-safe expiration and revocation lease bound to a server-corroborated
/// fenced Codex approval. Revoking it immediately invalidates in-flight writes
/// and unlinks any attached single-use osascript approval permit.
package final class FencedCodexApprovalLease: Equatable, @unchecked Sendable {
    let id = UUID()
    let expiresAt: Date
    private let lock = NSLock()
    private var revoked = false
    private var permits: [ObjectIdentifier: TerminalApprovalPermit] = [:]

    package init(expiresAt: Date) { self.expiresAt = expiresAt }
    package static func == (lhs: FencedCodexApprovalLease, rhs: FencedCodexApprovalLease) -> Bool { lhs.id == rhs.id }

    package func isValid(now: Date = Date()) -> Bool {
        lock.withLock { !revoked && now < expiresAt }
    }

    package func revoke() {
        let attached: [TerminalApprovalPermit] = lock.withLock {
            revoked = true
            let current = Array(permits.values)
            permits.removeAll()
            return current
        }
        for permit in attached { _ = permit.revoke() }
    }

    package func attach(_ permit: TerminalApprovalPermit) -> Bool {
        let valid: Bool = lock.withLock {
            guard !revoked, Date() < expiresAt else { return false }
            permits[ObjectIdentifier(permit)] = permit
            return true
        }
        if !valid { _ = permit.revoke() }
        return valid
    }

    package func detach(_ permit: TerminalApprovalPermit) {
        lock.withLock { _ = permits.removeValue(forKey: ObjectIdentifier(permit)) }
    }
}

/// Thread-safe expiration, live ownership/transcript revalidation, and revocation lease
/// exclusively for `agy` 4-choice approvals. Revoking it synchronously unlinks any attached
/// single-use osascript approval permit so an in-flight write cannot deliver after state change.
package final class AgyApprovalLease: Equatable, @unchecked Sendable {
    let id = UUID()
    let expiresAt: Date
    private let lock = NSLock()
    private var revoked = false
    private var permits: [ObjectIdentifier: TerminalApprovalPermit] = [:]
    private let revalidate: @Sendable () -> Bool

    package init(expiresAt: Date, revalidate: @escaping @Sendable () -> Bool = { true }) {
        self.expiresAt = expiresAt
        self.revalidate = revalidate
    }
    package static func == (lhs: AgyApprovalLease, rhs: AgyApprovalLease) -> Bool { lhs.id == rhs.id }

    package func isActive(now: Date = Date()) -> Bool {
        lock.withLock { !revoked && now < expiresAt }
    }

    package func isValid(now: Date = Date()) -> Bool {
        let active = isActive(now: now)
        guard active else { return false }
        guard revalidate() else {
            revoke()
            return false
        }
        return lock.withLock { !revoked && Date() < expiresAt }
    }

    package func revoke() {
        let attached: [TerminalApprovalPermit] = lock.withLock {
            revoked = true
            let current = Array(permits.values)
            permits.removeAll()
            return current
        }
        for permit in attached { _ = permit.revoke() }
    }

    package func attach(_ permit: TerminalApprovalPermit) -> Bool {
        let valid: Bool = lock.withLock {
            guard !revoked, Date() < expiresAt else { return false }
            permits[ObjectIdentifier(permit)] = permit
            return true
        }
        if !valid { _ = permit.revoke() }
        return valid
    }

    package func detach(_ permit: TerminalApprovalPermit) {
        lock.withLock { _ = permits.removeValue(forKey: ObjectIdentifier(permit)) }
    }
}

/// One exact screen to read or answer: a tab's tty, and Orca's pane handle when the host needs it.
public struct ScreenTarget: Equatable, Sendable {
    public var tty: String
    public var handle: String?
    /// Processes of the agent's foreground job. A host that reports its own foreground job
    /// must name one of these before any input is written.
    public var jobPIDs: [Int32]
    public var sourcePID: Int32?
    public var sourceStarted: String?
    /// Frozen when the original input stream is first bound, not per keystroke.
    public var sourceIdentity: TTYInputIdentity?
    /// Active server-corroboration lease for a Codex dialog containing code fences.
    /// Checked up to the final write boundary and revoked synchronously on cancel/policy change.
    package var fencedApprovalLease: FencedCodexApprovalLease? = nil
    /// Active ownership/transcript corroboration lease for an `agy` 4-choice dialog.
    package var agyApprovalLease: AgyApprovalLease? = nil
    /// Convenience view of `fencedApprovalLease` validity at the moment of access.
    package var serverVerifiedCodexApproval: Bool {
        get { fencedApprovalLease?.isValid() == true }
        set { fencedApprovalLease = newValue ? FencedCodexApprovalLease(expiresAt: Date().addingTimeInterval(30)) : nil }
    }
    public init(tty: String, handle: String? = nil, jobPIDs: [Int32] = [], sourcePID: Int32? = nil, sourceStarted: String? = nil,
                sourceIdentity: TTYInputIdentity? = nil) {
        self.tty = tty; self.handle = handle; self.jobPIDs = jobPIDs
        self.sourcePID = sourcePID; self.sourceStarted = sourceStarted
        self.sourceIdentity = sourceIdentity
    }
}

/// The per-host channel behind every screen connection. Tests replace these closures.
public struct ScreenHostAdapter: Sendable {
    var usesHostIPC = false
    func isolatedRead<T>(_ host:ScreenHost,waitForSlot:Bool = true,purpose:AutomationIPC.Purpose = .validation,
                         responsiveMonitor:Bool = false,_ read:@escaping @Sendable () throws -> T) async throws -> T {
        if usesHostIPC { return try await AutomationIPC.shared.read(host:host.title,waitForSlot:waitForSlot,purpose:purpose,
                                                                   responsiveMonitor:responsiveMonitor,body:read) }
        return try await Task.detached(priority:.userInitiated,operation:read).value
    }
    func dispatchInput<T>(_ host:ScreenHost,budget:TimeInterval = 30,admissionWait:TimeInterval = 0.8,_ body:@escaping @Sendable () throws -> T) async throws -> T {
        if usesHostIPC {
            return try await AutomationIPC.shared.input(host:host.title,budget:budget,admissionWait:admissionWait,body:body)
        }
        let work = Task.detached(priority:.userInitiated,operation:body)
        return try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
    }

    /// Terminal's keyboard sender reserves individual Apple events. Keep process discovery,
    /// focus checks, paste verification waits and CoreGraphics posts outside the host slot.
    package func dispatchKeyboardInput<T>(_ host: ScreenHost, admissionWait: TimeInterval = 0.8, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        guard host == .terminal, usesHostIPC else { return try await dispatchInput(host, admissionWait: admissionWait, body) }
        let epoch = AutomationIPC.shared.inputEpoch(host.title)
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard AutomationIPC.shared.inputEpoch(host.title) == epoch else { throw AutomationIPC.InputNotStarted(.invalidated) }
            return try TerminalKeyboard.$dispatchEpoch.withValue(epoch, operation: body)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func restartInput(_ host: ScreenHost, _ write: @escaping @Sendable () throws -> TerminalDelivery) async throws -> TerminalDelivery {
        try await dispatchInput(host,admissionWait:5,write)
    }

    public var screens: @Sendable ([ScreenTarget]) throws -> TerminalSnapshot
    var monitorDirectory: (@Sendable () throws -> TerminalTabDirectory)?
    package var monitorScreens: (@Sendable ([ScreenTarget], @escaping @Sendable (TerminalScreen) -> Void) throws -> TerminalSnapshot)?

    func readMonitor(_ targets: [ScreenTarget], host: ScreenHost, waitForSlot: Bool, progress: MonitorReadProgress) async throws -> (TerminalSnapshot, Set<String>) {
        do {
            return (try await isolatedRead(host, waitForSlot: waitForSlot || progress.responsive, purpose: .monitor,
                                           responsiveMonitor: progress.responsive) {
                progress.begin()
                defer { progress.finish() }
                guard let monitorScreens else { return try screens(targets) }
                return try monitorScreens(targets) { progress.record($0) }
            }, [])
        } catch {
            guard !Task.isCancelled, TerminalAppleEvents.isTransientReadFailure(error) else { throw error }
            let frames = progress.snapshot()
            guard !frames.isEmpty else { throw error }
            let pending = Set(targets.map(\.tty)).subtracting(frames.map(\.tty))
            return (TerminalSnapshot(screens: frames), pending)
        }
    }
    /// Explicit identity reads require a current title even when the monitor has cached one.
    var identityScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)?
    public var profileTitles: (@Sendable ([String]) throws -> [String: String])?
    public var presentationScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)?
    public var initialScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)?
    public var validationScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)?
    /// Explicit read-only scrollback; never used by monitoring or approval detection.
    public var history: (@Sendable (ScreenTarget) throws -> String)?
    public var approve: @Sendable (ScreenTarget, String, AgentKind) throws -> TerminalDelivery
    package var guardedApproval: (@Sendable (ScreenTarget, String, AgentKind, TerminalApprovalPermit) throws -> TerminalDelivery)?

    package func dispatchApproval(_ host: ScreenHost, target: ScreenTarget, screen: String, agent: AgentKind) async throws -> TerminalDelivery {
        guard let guardedApproval else {
            return try await dispatchInput(host,budget:10,admissionWait:AutomationIPC.approvalWait) {
                if let lease = target.fencedApprovalLease, !lease.isValid() {
                    throw AutomationIPC.InputNotStarted(.invalidated)
                }
                if agent == .agy {
                    guard let agyLease = target.agyApprovalLease, agyLease.isValid() else {
                        throw AutomationIPC.InputNotStarted(.invalidated)
                    }
                }
                return try approve(target, screen, agent)
            }
        }
        // Both processes must unlink the same single-use file. If the timeout
        // handler or lease revocation wins, even an osascript that wakes up later cannot send input.
        let lease = target.fencedApprovalLease
        let agyLease = agent == .agy ? target.agyApprovalLease : nil
        if agent == .agy, agyLease == nil {
            throw AutomationIPC.InputNotStarted(.invalidated)
        }
        let permit = try TerminalApprovalPermit()
        defer {
            agyLease?.detach(permit)
            lease?.detach(permit)
            _ = permit.revoke()
        }
        if let lease, !lease.attach(permit) {
            throw AutomationIPC.InputNotStarted(.invalidated)
        }
        if let agyLease, !agyLease.attach(permit) {
            throw AutomationIPC.InputNotStarted(.invalidated)
        }
        do {
            let delivery = try await withTaskCancellationHandler {
                try await dispatchInput(host,budget:10,admissionWait:AutomationIPC.approvalWait) {
                    if let lease, !lease.isValid() {
                        throw AutomationIPC.InputNotStarted(.invalidated)
                    }
                    if let agyLease, !agyLease.isValid() {
                        throw AutomationIPC.InputNotStarted(.invalidated)
                    }
                    return try guardedApproval(target, screen, agent, permit)
                }
            } onCancel: { _ = permit.revoke() }
            if Task.isCancelled, permit.revoke() { throw AutomationIPC.InputNotStarted(.invalidated) }
            return delivery
        } catch {
            if error is CancellationError, permit.revoke() { throw AutomationIPC.InputNotStarted(.invalidated) }
            if TerminalAppleEvents.isTransientReadFailure(error), permit.revoke() {
                throw AutomationIPC.InputNotStarted(.timeout)
            }
            throw error
        }
    }
    var supportsDirectChildApproval = false
    package var terminalIsInBackground: @Sendable () -> Bool = { false }
    /// nil means the host revealed the tab but reports no window frame to highlight.
    public var reveal: @Sendable (ScreenTarget) throws -> TerminalWindowBounds?
    /// Sends a message into a Codex composer stopped at the given region (see `CodexCapacityStop`).
    public var resume: @Sendable (ScreenTarget, String, String) throws -> ResumeDelivery
    public var completeResume: (@Sendable (ScreenTarget, CodexCapacityStop) throws -> ResumeDelivery)?
    /// The source is an already verified, idle original shell after an observed CLI error.
    public var restart: (@Sendable (ScreenTarget, String, String) throws -> TerminalDelivery)?
    var checkedTypeLine: (@Sendable (ScreenTarget, String, String) throws -> TerminalDelivery)?
    public var typeLine: (@Sendable (ScreenTarget, String) throws -> TerminalDelivery)?
    /// A direct terminal write. Must never activate a window or fall back to keyboard events.
    public var backgroundInput: (@Sendable (ScreenTarget, String, AgentKind, RemoteTerminalInput) throws -> TerminalDelivery)?
    /// Only for an authorized single Escape on a verified running response.
    var backgroundInterruptInput: (@Sendable (ScreenTarget, String, AgentKind, RemoteTerminalInput) throws -> TerminalDelivery)?
    /// Only for an engine-owned Codex status modal. Never sends keyboard events.
    var backgroundStatusInput: (@Sendable (ScreenTarget, String, AgentKind, RemoteTerminalInput) throws -> TerminalDelivery)?
    /// Whether an exact-screen arrow and Escape can reach this tab without selecting it.
    var canNavigateStatusModal: (@Sendable (String) -> Bool)?
    public var replacementShell: (@Sendable (ScreenTarget) throws -> ProcessRecord)?
    public var replacementShellValid: (@Sendable (ScreenTarget,ProcessRecord) throws -> Bool)?
    public var goalInterrupt: (@Sendable (ScreenTarget,String) throws -> TerminalDelivery)?
    /// Native tab metadata only. Never writes to the CLI composer or changes focus.
    public var setTabLabel: (@Sendable (ScreenTarget,TerminalTabLabel) throws -> String)?
    public var input: @Sendable (ScreenTarget, String, AgentKind, RemoteTerminalInput) throws -> TerminalDelivery
    public init(screens: @escaping @Sendable ([ScreenTarget]) throws -> TerminalSnapshot,
                approve: @escaping @Sendable (ScreenTarget, String, AgentKind) throws -> TerminalDelivery,
                reveal: @escaping @Sendable (ScreenTarget) throws -> TerminalWindowBounds?,
                resume: @escaping @Sendable (ScreenTarget, String, String) throws -> ResumeDelivery = { _, _, _ in .missingTarget },
                completeResume: (@Sendable (ScreenTarget, CodexCapacityStop) throws -> ResumeDelivery)? = nil,
                restart: (@Sendable (ScreenTarget, String, String) throws -> TerminalDelivery)? = nil,
                input: @escaping @Sendable (ScreenTarget, String, AgentKind, RemoteTerminalInput) throws -> TerminalDelivery = { _, _, _, _ in .missingTarget },
                presentationScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)? = nil,
                initialScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)? = nil,
                validationScreens: (@Sendable ([ScreenTarget]) throws -> TerminalSnapshot)? = nil,
                history:(@Sendable (ScreenTarget) throws -> String)? = nil,
                replacementShell:(@Sendable (ScreenTarget) throws -> ProcessRecord)? = nil,
                replacementShellValid:(@Sendable (ScreenTarget,ProcessRecord) throws -> Bool)? = nil,
                goalInterrupt:(@Sendable (ScreenTarget,String) throws -> TerminalDelivery)? = nil,
                setTabLabel:(@Sendable (ScreenTarget,TerminalTabLabel) throws -> String)? = nil) {
        self.screens = screens; self.approve = approve; self.reveal = reveal; self.resume = resume; self.completeResume = completeResume; self.restart = restart; self.input = input
        self.presentationScreens = presentationScreens
        self.initialScreens = initialScreens
        self.validationScreens = validationScreens
        self.goalInterrupt=goalInterrupt
        self.setTabLabel=setTabLabel
        self.history=history;self.replacementShell=replacementShell;self.replacementShellValid=replacementShellValid
    }
    func readForValidation(_ targets: [ScreenTarget], host: ScreenHost) async throws -> TerminalSnapshot {
        try await isolatedRead(host) { try self.readForValidation(targets) }
    }

    public func readForValidation(_ targets: [ScreenTarget]) throws -> TerminalSnapshot {
        try (validationScreens ?? screens)(targets)
    }
    public static func live(_ host: ScreenHost, terminalReader: (@Sendable ([String]) throws -> TerminalSnapshot)? = nil) -> ScreenHostAdapter {
        switch host {
        case .terminal:
            var adapter = ScreenHostAdapter(screens: { try TerminalAdapter.screens(ttys: $0.map(\.tty), includeCursor: false, purpose: .monitor) },
                approve: { try TerminalAdapter.approve(tty: $0.tty, expectedScreen: $1, agent: $2, permit: nil, fencedLease: $0.fencedApprovalLease, agyLease: $0.agyApprovalLease, sourcePID: $0.sourcePID, sourceStarted: $0.sourceStarted) },
                reveal: { try TerminalAdapter.reveal(tty: $0.tty) },
                resume: { try TerminalAdapter.resume(target: $0, region: $1, text: $2) },
                completeResume: { try TerminalAdapter.completeResume(target: $0, stop: $1) },
                restart: { try TerminalAdapter.restart(target:$0,expected:$1,command:$2) },
                input: { try RemoteTerminalAdapter.input(host: .terminal, target: $0, expected: $1, agent: $2, input: $3) },
                presentationScreens: { try TerminalAdapter.remoteScreens(ttys: $0.map(\.tty)) },
                initialScreens: { try TerminalAdapter.remoteScreens(ttys: $0.map(\.tty), includeCursor: false) },
                validationScreens: { try TerminalAdapter.screens(ttys:$0.map(\.tty),includeCursor:false,includeTitles:false,purpose:.validation) },
                history:{try TerminalAppleEvents.history(tty:$0.tty)},
                replacementShell:{try CodexReplacementTab.prepare($0)},replacementShellValid:{try CodexReplacementTab.sameWindow($0,shell:$1)},
                goalInterrupt:{try TerminalGoalInterrupt.deliver(target:$0,expected:$1)},
                setTabLabel:{try TerminalTabLabelAdapter.apply(host:.terminal,target:$0,label:$1)})
            adapter.identityScreens = { try TerminalAdapter.screens(ttys: $0.map(\.tty), includeCursor: false, freshTitles: true) }
            adapter.checkedTypeLine = { try TerminalAdapter.typeLine(target: $0, text: $1, expected: $2) }
            adapter.typeLine = { try TerminalAdapter.typeLine(target: $0, text: $1) }
            adapter.supportsDirectChildApproval = true
            adapter.terminalIsInBackground = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier != ScreenHost.terminal.bundleID }
            adapter.backgroundInput = { try TerminalDeviceInput.deliverBackground(target: $0, screen: $1, agent: $2, input: $3) }
            adapter.backgroundInterruptInput = { try TerminalDeviceInput.deliverMemberInterrupt(target: $0, screen: $1, agent: $2, input: $3) }
            adapter.backgroundStatusInput = { try TerminalDeviceInput.deliverBackgroundStatus(target: $0, screen: $1, agent: $2, input: $3) }
            adapter.canNavigateStatusModal = { tty in
                let environment = TerminalKeyboard.Environment.live
                guard environment.trusted(), environment.postingAllowed(), environment.frontmost(),
                      let window = try? environment.metadata(tty), window.selected, !window.minimized else { return false }
                return environment.focused(window)
            }
            if terminalReader == nil { adapter.profileTitles = { try TerminalAppleEvents.profileTitles($0) } }
            adapter.usesHostIPC = terminalReader == nil
            if terminalReader == nil {
                adapter.guardedApproval = { target, screen, agent, permit in
                    try TerminalAdapter.approve(tty: target.tty, expectedScreen: screen, agent: agent, permit: permit, fencedLease: target.fencedApprovalLease, agyLease: target.agyApprovalLease, sourcePID: target.sourcePID, sourceStarted: target.sourceStarted)
                }
                adapter.monitorDirectory = { try TerminalAppleEvents.monitorDirectory() }
                adapter.monitorScreens = { targets, observed in
                    try TerminalAdapter.screens(ttys: targets.map(\.tty), includeCursor: false,
                        includeTitles: false, purpose: .monitor, observed: observed)
                }
            }
            if let terminalReader {
                adapter.screens = { try terminalReader($0.map(\.tty)) }
                adapter.identityScreens = nil
                adapter.validationScreens = nil
                adapter.history=nil
            }
            return adapter
        case .iterm:
            var adapter = ScreenHostAdapter(screens: { try ITermAdapter.screens(ttys: $0.map(\.tty)) },
                approve: { try ITermAdapter.approve(target: $0, expectedScreen: $1, agent: $2) },
                reveal: { try ITermAdapter.reveal(tty: $0.tty) },
                resume: { try ITermAdapter.resume(target: $0, region: $1, text: $2) },
                completeResume: { try ITermAdapter.completeResume(target: $0, stop: $1) },
                restart: { try ITermAdapter.restart(target:$0,expected:$1,command:$2) },
                input: { try RemoteTerminalAdapter.input(host: .iterm, target: $0, expected: $1, agent: $2, input: $3) },
                setTabLabel:{try TerminalTabLabelAdapter.apply(host:.iterm,target:$0,label:$1)})
            adapter.guardedApproval = { target, screen, agent, permit in
                try ITermAdapter.approve(target: target, expectedScreen: screen, agent: agent, permit: permit)
            }
            adapter.supportsDirectChildApproval = true
            adapter.profileTitles = { ttys in
                let snapshot = try ITermAdapter.screens(ttys: ttys, titlesOnly: true)
                let failed = Set(snapshot.failures.compactMap(\.tty))
                guard !snapshot.failures.contains(where: { $0.tty == nil }) else { return [:] }
                return Dictionary(grouping: snapshot.screens, by: \.tty).compactMapValues { rows in
                    guard rows.count == 1, !failed.contains(rows[0].tty) else { return nil }
                    return rows[0].title
                }
            }
            adapter.usesHostIPC = true
            return adapter
        case .orca:
            return ScreenHostAdapter(screens: { try OrcaAdapter.screens(targets: $0) },
                approve: { try OrcaAdapter.approve(target: $0, expectedScreen: $1, agent: $2) },
                reveal: { try OrcaAdapter.reveal(target: $0); return nil },
                resume: { try OrcaAdapter.resume(target: $0, region: $1, text: $2) },
                completeResume: { try OrcaAdapter.completeResume(target: $0, stop: $1) },
                input: { try RemoteTerminalAdapter.input(host: .orca, target: $0, expected: $1, agent: $2, input: $3) })
        case .tmux:
            return TmuxRelay.shared.adapter
        case .pty:
            // An engine installs its own manager here. No global PTYs or slave writes.
            return ScreenHostAdapter(screens: { _ in TerminalSnapshot() }, approve: { _, _, _ in .missingTarget }, reveal: { _ in nil })
        }
    }
}

enum AutomationScript {
    static let terminalTypingGuard = """
    function inputHeld(tty) {
      if (!app.frontmost()) return false;
      try {
        ObjC.import('CoreGraphics');
        const idle = Math.min($.CGEventSourceSecondsSinceLastEventType(1, 10), $.CGEventSourceSecondsSinceLastEventType(1, 11));
        const flags = Number($.CGEventSourceFlagsState(1));
        if (!Number.isFinite(idle) || idle < 0 || !Number.isFinite(flags)) return true;
        if (idle >= 1.5 && !(flags & 0x1e0000)) return false;
        if (typeof app.windows !== 'function') return true;
        const all = app.windows();
        if (!Array.isArray(all)) return true;
        const visibleFront = [];
        let nonDocumentFront = 0;
        let allMinimized = true;
        for (const w of all) {
          if (typeof w.frontmost !== 'function' || typeof w.miniaturized !== 'function' || typeof w.tabs !== 'function') {
            return true;
          }
          const isFront = w.frontmost();
          const isMin = w.miniaturized();
          if (typeof isFront !== 'boolean' || typeof isMin !== 'boolean') return true;
          if (!isMin) allMinimized = false;
          if (!isFront || isMin) continue;
          const tabs = w.tabs();
          if (!Array.isArray(tabs)) return true;
          if (tabs.length > 0) visibleFront.push(w);
          else nonDocumentFront++;
        }
        if (visibleFront.length === 1 && nonDocumentFront === 0) {
          const selected = visibleFront[0].selectedTab().tty();
          return typeof selected !== 'string' || !selected.startsWith('/dev/') || selected === tty;
        }
        if (visibleFront.length === 0 && (nonDocumentFront === 1 || all.length === 0 || allMinimized)) {
          return false;
        }
        return true;
      } catch (_) { return true; }
    }
    """
    static let itermTypingGuard = typingGuard(activeTTY: "app.currentWindow().currentSession().tty()")
    private static func typingGuard(activeTTY: String) -> String {
        """
        function inputHeld(tty) {
          if (!app.frontmost()) return false;
          try {
            ObjC.import('CoreGraphics');
            const idle = Math.min($.CGEventSourceSecondsSinceLastEventType(1, 10), $.CGEventSourceSecondsSinceLastEventType(1, 11));
            const flags = Number($.CGEventSourceFlagsState(1));
            if (!Number.isFinite(idle) || idle < 0 || !Number.isFinite(flags)) return true;
            if (idle >= 1.5 && !(flags & 0x1e0000)) return false;
            const selected = \(activeTTY);
            return typeof selected !== 'string' || !selected.startsWith('/dev/') || selected === tty;
          } catch (_) { return true; }
        }
        """
    }

    static let terminalSelectionGuard = """
    function preservesSelection(tty) {
      if (!app.frontmost()) return true;
      try {
        const front = app.windows[0];
        return front.exists() && !front.miniaturized() && front.selectedTab().tty() === tty;
      } catch (_) { return false; }
    }
    """

    static func run(_ body: String, app: String, denied: TerminalAdapterError, timeout: TimeInterval = 8, readOnly: Bool = false, admissionWait: TimeInterval = 1.5) throws -> String {
        let result = try AutomationIPC.shared.run(host:app,readOnly:readOnly,budget:timeout,admissionWait:admissionWait) {
            let remaining = try AutomationIPC.shared.remainingBudget(upTo: timeout)
            return try CommandRunner.run("/usr/bin/osascript", ["-l", "JavaScript"], timeout: remaining, input: Data(body.utf8),
                                         qualityOfService: app == "Terminal" ? .userInitiated : nil)
        }
        guard result.status == 0 else {
            if result.error.contains("-1743") || result.error.contains("-1744") { AutomationIPC.shared.revokePermission(app); throw denied }
            throw AppError.message("\(app) 연결 실패: \(result.error.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func literal(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]), as: UTF8.self)
    }
    static let approvalDialog = """
        function normalize(text) { return String(text).normalize('NFC').replace(/\\r\\n?/g, '\\n'); }
        function activeDialog(text) {
          const lines = normalize(text).split('\\n');
          while (lines.length && !lines[lines.length - 1].trim()) lines.pop();
          if (target.agent === 'claude' || target.agent === 'agy') return lines.join('\\n');
          const heading = normalize(target.dialog).split('\\n')[0].trim();
          let start = -1;
          for (let index = 0; index < lines.length; index++) if (lines[index].trim() === heading) start = index;
          return start < 0 ? null : lines.slice(start).join('\\n');
        }
        """
    static let consumeApprovalPermit = """
        if (target.agent === 'agy' && (typeof target.agyExpiresAt !== 'number' || !Number.isFinite(target.agyExpiresAt) || !target.permit)) return 'screenChanged';
        if (target.fencedExpiresAt && Date.now() > target.fencedExpiresAt) return 'screenChanged';
        if (target.agyExpiresAt !== undefined && Date.now() >= target.agyExpiresAt) return 'screenChanged';
        if (target.permit) {
          ObjC.bindFunction('unlink', ['int', ['char *']]);
          if (target.agyExpiresAt !== undefined && Date.now() >= target.agyExpiresAt) return 'screenChanged';
          if (Number($.unlink(target.permit)) !== 0) return 'missingTarget';
        }
        """
    /// Scripts compare the dialog exactly as the detector returned it.
    static func dialogData(tty: String, expectedScreen: String, agent: AgentKind, permit: TerminalApprovalPermit? = nil, serverVerifiedCodex: Bool = false, fencedLease: FencedCodexApprovalLease? = nil, agyLease: AgyApprovalLease? = nil) throws -> JSONObject {
        guard agent != .shell else { throw AppError.message("일반 셸에는 승인 입력을 전달할 수 없습니다.") }
        if let fencedLease, !fencedLease.isValid() {
            throw AppError.message("코드 블록 승인 검증이 만료되거나 취소되었습니다.")
        }
        if agent == .agy {
            guard let agyLease, agyLease.isValid() else {
                throw AppError.message("agy 승인 검증이 없거나 만료·취소되었습니다.")
            }
        }
        let useVerified = (fencedLease?.isValid() == true || (fencedLease == nil && serverVerifiedCodex)) && agent == .codex
        let prompt = useVerified
            ? PromptDetector.detectServerVerifiedCodex(expectedScreen)
            : PromptDetector.detect(expectedScreen, agent: agent)
        guard let prompt else { throw AppError.message("승인 요청의 내용과 선택지를 확인하지 못했습니다.") }
        var target: JSONObject = ["tty": tty, "dialog": prompt.dialog, "agent": agent.rawValue]
        if let permit { target["permit"] = permit.path }
        if let fencedLease { target["fencedExpiresAt"] = fencedLease.expiresAt.timeIntervalSince1970 * 1000 }
        if agent == .agy, let agyLease { target["agyExpiresAt"] = agyLease.expiresAt.timeIntervalSince1970 * 1000 }
        return target
    }
}

public enum TerminalDelivery: String, Codable, Sendable { case sent, screenChanged, missingTarget, agentMissing, inputHeld }

public struct TerminalWindowBounds: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    /// Terminal uses a top-left desktop origin; AppKit uses the primary screen's bottom-left.
    public func appKitFrame(primaryScreenHeight: Double) -> CGRect? {
        guard [x, y, width, height, primaryScreenHeight].allSatisfy(\.isFinite), width > 0, height > 0 else { return nil }
        let bottom = primaryScreenHeight - y - height
        guard bottom.isFinite else { return nil }
        return CGRect(x: x, y: bottom, width: width, height: height)
    }
}

public struct TerminalWindowMetadata: Equatable, Sendable {
    public var tty: String
    public var windowID: UInt32
    public var ownerPID: Int32
    public var ownerBundleID: String
    public var selected: Bool
    public var minimized: Bool
    public var bounds: TerminalWindowBounds?
    public var bindingToken: String?
    public init(tty: String, windowID: UInt32, ownerPID: Int32, ownerBundleID: String, selected: Bool, minimized: Bool, bounds: TerminalWindowBounds? = nil, bindingToken: String? = nil) {
        self.tty = tty; self.windowID = windowID; self.ownerPID = ownerPID; self.ownerBundleID = ownerBundleID
        self.selected = selected; self.minimized = minimized; self.bounds = bounds; self.bindingToken = bindingToken
    }
}

public enum TerminalAdapter {
    private static func boundResumeTarget(_ target: ScreenTarget) -> ScreenTarget? {
        guard let pid = target.sourcePID, let started = target.sourceStarted, target.jobPIDs.contains(pid),
              let identity = try? TTYInputIdentity.capture(pid: pid), identity.processStart == started else { return nil }
        var bound = target
        if let original = target.sourceIdentity, !identity.sameProcess(as: original) { return nil }
        bound.sourceIdentity = target.sourceIdentity ?? identity
        return bound
    }
    private static func resumeRead(_ target: ScreenTarget) throws -> String {
        guard let screen = try screens(ttys: [target.tty], includeCursor: false, includeTitles: false, purpose: .validation).screens.first(where: { $0.tty == target.tty }) else {
            throw AppError.message("재시도할 원본 터미널 화면을 확인하지 못했습니다.")
        }
        return screen.contents
    }
    public static func resume(target: ScreenTarget, region: String, text: String) throws -> ResumeDelivery {
        guard TerminalInputClient.shared.isAvailable else { throw AppError.message(TerminalDeviceInput.unavailableBeforeInputMessage) }
        guard let bound = boundResumeTarget(target) else { return .agentMissing }
        let agent = CodexResumeCheck.agent(in: region)
        return try VerifiedResumeInput.deliver(region: region, text: text, read: { try resumeRead(bound) }, write: { expected,input in
            guard try resumeRead(bound) == expected else { return .screenChanged }
            if agent == .codex, text == CodexCapacityStop.goalResumeText, input.kind == .enter {
                return try TerminalDeviceInput.submitGoalDraft(target: bound, screen: expected)
            }
            return try TerminalDeviceInput.deliver(target: bound, agent: agent, input: input, screen: expected)
        })
    }
    public static func completeResume(target: ScreenTarget, stop: CodexCapacityStop) throws -> ResumeDelivery {
        let goal = stop.agent == .codex && stop.continuationText == CodexCapacityStop.goalResumeText
        guard goal || TerminalInputClient.shared.isAvailable else { throw AppError.message(TerminalDeviceInput.unavailableBeforeInputMessage) }
        guard let bound = boundResumeTarget(target) else { return .agentMissing }
        return try VerifiedResumeInput.complete(stop: stop, read: { try resumeRead(bound) }, write: { expected,input in
            guard try resumeRead(bound) == expected else { return .screenChanged }
            if goal { return try TerminalDeviceInput.submitGoalDraft(target: bound, screen: expected) }
            return try TerminalDeviceInput.deliver(target: bound, agent: stop.agent, input: input, screen: expected)
        })
    }
    public static func completeResumeScript(tty: String, stop: CodexCapacityStop) throws -> String {
        let data = try AutomationScript.literal(["tty": tty, "region": stop.region, "text": stop.continuationText, "footer": stop.composerFooter as Any? ?? NSNull()])
        return """
        (() => {
          const app = Application('com.apple.Terminal'), target = \(data);
          \(AutomationScript.terminalSelectionGuard)
          \(CodexResumeScript.functions)
          function skipClosed(read) {
            try { return read(); } catch (error) {
              if (Number(error.errorNumber || error.number) === -1743 || String(error).includes('-1743')) throw error;
              return null;
            }
          }
          if (app.running()) for (const window of app.windows()) for (const tab of skipClosed(() => window.tabs()) || []) {
            if (skipClosed(() => tab.tty()) !== target.tty) continue;
            const read = () => tab.contents(), before = resumeRows(read());
            const enter = () => { if (!tab.processes().some(p => p.toLowerCase().includes(resumeAgent(target.region)))) return false;
              if (!preservesSelection(target.tty)) return false;
              app.doScript('', {in:tab}); return true; };
            return submitDraft(read, enter, before, target.region, String(target.text).normalize('NFC'), target.footer);
          }
          return 'missingTarget';
        })();
        """
    }
    public static func restart(target: ScreenTarget, expected: String, command: String) throws -> TerminalDelivery {
        let output = try AutomationScript.run(restartScript(target:target,expected:expected,command:command),app:"Terminal",denied:.permissionDenied)
        guard let result = TerminalDelivery(rawValue:output) else { throw AppError.message("같은 대화 복구 명령의 전달 결과를 확인하지 못했습니다.") }
        return result
    }
    package static func claudeLinePayload(_ text: String) throws -> String {
        guard text.count <= 8000, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AppError.message("한 줄 메시지만 입력할 수 있습니다.")
        }
        guard !text.isEmpty else { return "" }
        return "\u{1b}[200~" + text.precomposedStringWithCanonicalMapping + "\u{1b}[201~"
    }
    public static func typeLine(target: ScreenTarget, text: String, expected: String? = nil) throws -> TerminalDelivery {
        guard let bound = boundResumeTarget(target), let identity = bound.sourceIdentity,
              identity.uid == getuid(), identity.effectiveUID == geteuid(), identity.processGroup == identity.foregroundGroup,
              NativeTerminalDevice.matches(target.tty, device: dev_t(bitPattern: identity.device)) else { return .agentMissing }
        let screen: String
        if let expected { screen = expected }
        else {
            screen = try resumeRead(bound)
            guard !text.isEmpty, ClaudeComposerReadiness.isEmpty(screen), !RemoteMessageReadiness.hasMenu(screen, agent: .claude) else { return .screenChanged }
        }
        guard let process = try ProcessDiscovery.read(pid: identity.pid).first(where: {
            $0.pid == identity.pid && $0.started == bound.sourceStarted && "/dev/" + $0.tty == bound.tty && $0.agent == .claude && $0.isForeground
        }) else { return .agentMissing }
        let body = try typeLineScript(target: bound, text: text, expected: screen, processName: (process.executable as NSString).lastPathComponent)
        let output = try AutomationScript.run(body, app: "Terminal", denied: .permissionDenied)
        guard let result = TerminalDelivery(rawValue: output) else {
            throw AppError.message("터미널 입력의 전달 결과를 확인하지 못했습니다.")
        }
        return result
    }
    package static func typeLineScript(target: ScreenTarget, text: String, expected: String, processName: String = "claude") throws -> String {
        let literal = try AutomationScript.literal(["tty": target.tty, "text": try claudeLinePayload(text), "expected": expected, "processName": processName])
        return """
        (() => {
          const app = Application('com.apple.Terminal'), target = \(literal);
          \(AutomationScript.terminalTypingGuard)
          \(TerminalProfileScriptQueries.inputTabs)
          if (!app.running()) return 'missingTarget';
          const matches = inputTabs(target.tty, true);
          if (matches.length !== 1) return 'missingTarget';
          const tab = matches[0];
          if (inputHeld(target.tty)) return 'inputHeld';
          if (tab.tty() !== target.tty) return 'missingTarget';
          const jobs = tab.processes().map(job => String(job).split('/').pop());
          if (!jobs.includes('claude') && !jobs.includes(target.processName)) return 'agentMissing';
          const normalize = value => String(value).normalize('NFC').replace(/\\r\\n?/g, '\\n');
          if (normalize(tab.contents()) !== normalize(target.expected)) return 'screenChanged';
          if (inputHeld(target.tty)) return 'inputHeld';
          app.doScript(target.text, {in: tab});
          return 'sent';
        })();
        """
    }
    public static func restartScript(target: ScreenTarget, expected: String, command: String) throws -> String {
        let literal = try AutomationScript.literal(["tty":target.tty,"screen":expected,"command":command] as JSONObject)
        return """
        (() => {
          const app = Application('com.apple.Terminal'), target = \(literal);
          \(AutomationScript.terminalSelectionGuard)
          const normalize = text => String(text).normalize('NFC').replace(/\\r\\n?/g,'\\n');
          if (!app.running()) return 'missingTarget';
          for (const window of app.windows()) for (const tab of window.tabs()) {
            if (tab.tty() !== target.tty) continue;
            if (normalize(tab.contents()) !== normalize(target.screen)) return 'screenChanged';
            const jobs = tab.processes().map(p => String(p).toLowerCase()).filter(p => p !== 'login');
            if (jobs.length !== 1 || !/^(?:-)?(?:\(SessionExitRecovery.scriptShellNames))$/.test(jobs[0])) return 'agentMissing';
            if (!preservesSelection(target.tty)) return 'screenChanged';
            app.doScript(String(target.command).normalize('NFC'), {in:tab});
            return 'sent';
          }
          return 'missingTarget';
        })();
        """
    }
    public static func windowMetadata(tty: String, host: ScreenHost = .terminal) throws -> TerminalWindowMetadata? {
        if host == .terminal { return try TerminalAppleEvents.windowMetadata(tty: tty) }
        guard host == .iterm else { return nil }
        let output = try AutomationScript.run(windowMetadataScript(tty: tty, host: host), app: host.title,
            denied: host == .terminal ? .permissionDenied : .automationDenied(host.title), timeout: 3, readOnly: true)
        return try windowMetadata(output:output,tty:tty,host:host)
    }
    /// Verify scripting selection against the current WindowServer owner.
    /// Profile focus can return the same selection in its existing event.
    static func windowMetadata(output:String,tty:String,host:ScreenHost = .terminal) throws -> TerminalWindowMetadata? {
        if output == "null" { return nil }
        struct Selection: Decodable { var tty: String; var windowID: UInt32; var selected: Bool; var minimized: Bool }
        let selection = try JSONDecoder().decode(Selection.self, from: Data(output.utf8))
        guard selection.tty == tty else { return nil }
        return windowMetadata(tty: tty, windowID: selection.windowID, selected: selection.selected, minimized: selection.minimized, host: host)
    }

    static func windowMetadata(tty: String, windowID: UInt32, selected: Bool, minimized: Bool,
                               host: ScreenHost, expectedOwnerPID: Int32? = nil) -> TerminalWindowMetadata? {
        guard windowID > 0, let window = TerminalCursorReader.windowInfo(windowID: windowID).first(where: {
                  ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID }),
              let ownerPID = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              expectedOwnerPID == nil || expectedOwnerPID == ownerPID,
              let owner = TerminalProcessLookup.ownerBundle(pid:ownerPID), owner == host.bundleID else { return nil }
        let bounds = TerminalCursorReader.windowBounds(window).map {
            TerminalWindowBounds(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height)
        }
        return TerminalWindowMetadata(tty: tty, windowID: windowID, ownerPID: ownerPID, ownerBundleID: owner,
            selected: selected, minimized: minimized, bounds: bounds)
    }
    public static func windowMetadataScript(tty: String, host: ScreenHost = .terminal) throws -> String {
        guard [.terminal, .iterm].contains(host) else { throw RemoteHTTPError(400, "이 앱은 정확한 원본 창 주소를 제공하지 않습니다.") }
        let value = try AutomationScript.literal(tty)
        let lookup = host == .terminal ? """
          for (const tab of skip(() => window.tabs()) || []) {
            const tty = skip(() => tab.tty()); if (tty !== wanted) continue;
            const selected = skip(() => window.selectedTab().tty()) === wanted && skip(() => tab.selected()) === true;
            return result(window, tty, selected);
          }
        """ : """
          for (const tab of skip(() => window.tabs()) || []) for (const session of skip(() => tab.sessions()) || []) {
            const tty = skip(() => session.tty()); if (tty !== wanted) continue;
            const tabID = skip(() => tab.id()), currentTabID = skip(() => window.currentTab().id());
            const selected = tabID !== null && currentTabID === tabID && skip(() => tab.currentSession().tty()) === wanted;
            return result(window, tty, selected);
          }
        """
        return """
        (() => {
        const app = Application('\(host.bundleID)'), wanted = \(value);
        function skip(read) { try { return read(); } catch(error) {
          if (Number(error.errorNumber || error.number) === -1743 || String(error).includes('-1743')) throw error;
          return null;
        } }
        function result(window, tty, selected) {
          const id = Number(skip(() => window.id()));
          if (!Number.isSafeInteger(id) || id <= 0 || id > 4294967295) return 'null';
          return JSON.stringify({tty,windowID:id,selected,minimized:skip(() => window.miniaturized()) === true});
        }
        if (app.running()) for (const window of app.windows()) {
          \(lookup)
        }
        return 'null';
        })();
        """
    }
    private static func javascript(_ body: String) throws -> String {
        try AutomationScript.run(body, app: "Terminal", denied: .permissionDenied)
    }
    private static func literal(_ object: Any) throws -> String { try AutomationScript.literal(object) }
    public static func screens(ttys: [String], includeCursor: Bool = true, includeTitles: Bool = true,
                               purpose: RemoteTerminalPerformance.NativePurpose = .other, freshTitles: Bool = false,
                               titleSources: [String: String] = [:], observed: ((TerminalScreen) -> Void)? = nil) throws -> TerminalSnapshot {
        guard let snapshot = try TerminalAppleEvents.screens(ttys: ttys, includeTitles: includeTitles,
            includeCursor: includeCursor, purpose: purpose, freshTitles: freshTitles, titleSources: titleSources, observed: observed,
            fallback: { wanted in
                guard try TerminalAppleEvents.readPermission() else { throw TerminalAdapterError.permissionDenied }
                return try scriptScreens(ttys: ttys, includeCursor: includeCursor, includeTitles: !wanted.isEmpty, titleTTYS: Array(wanted))
            }) else { throw AppError.message("Terminal 화면 읽기 결과를 확인하지 못했습니다.") }
        return snapshot
    }
    /// The engine has just checked Automation, including before cached frames.
    /// Each native send still enforces current OS permission without prompting.
    static func remoteScreens(ttys: [String], includeCursor: Bool = true) throws -> TerminalSnapshot {
        try TerminalRemoteRead.read(native: {
            try TerminalAppleEvents.screens(ttys: ttys, includeTitles: false, includeCursor: includeCursor,
                purpose: includeCursor ? .liveFrame : .firstFrame)
        }, fallbackPermission: {
            try TerminalAppleEvents.readPermission()
        }, script: {
            try scriptScreens(ttys: ttys, includeCursor: includeCursor, includeTitles: false)
        })
    }
    private static func scriptScreens(ttys: [String], includeCursor: Bool, includeTitles: Bool, titleTTYS: [String]? = nil) throws -> TerminalSnapshot {
        let output = try AutomationScript.run(screenScript(ttys:ttys,includeCursor:includeCursor,includeTitles:includeTitles,titleTTYS:titleTTYS),app:"Terminal",denied:.permissionDenied,timeout:5,readOnly:true)
        let data = Data(output.utf8)
        var snapshot = try JSONDecoder().decode(TerminalSnapshot.self, from: data)
        guard includeCursor else { return snapshot }
        let records = (try? JSONSerialization.jsonObject(with: data) as? JSONObject)?["screens"] as? [JSONObject] ?? []
        var recordsByTTY: [String: JSONObject] = [:]
        recordsByTTY.reserveCapacity(records.count)
        for record in records {
            if let tty = record["tty"] as? String, recordsByTTY[tty] == nil { recordsByTTY[tty] = record }
        }
        for index in snapshot.screens.indices {
            guard let metadata = recordsByTTY[snapshot.screens[index].tty]?["cursorWindow"] as? JSONObject,
                  let windowID = metadata["windowID"] as? UInt32,
                  let title = metadata["title"] as? String else { continue }
            let visible = TerminalCursorReader.snapshot(screen: snapshot.screens[index].contents, windowID: windowID, title: title)
            snapshot.screens[index].display = visible
            if visible?.screen == snapshot.screens[index].contents { snapshot.screens[index].cursor = visible?.cursor }
        }
        return snapshot
    }
    /// Exposed for contract tests against Terminal's scripting dictionary, without sending Apple events.
    public static func screenScript(ttys: [String], includeCursor: Bool = true, includeTitles: Bool = true, titleTTYS: [String]? = nil) throws -> String {
        let allowed = try literal(ttys)
        return """
        (() => {
        const app = Application('com.apple.Terminal');
        const allowed = new Set(\(allowed)), titleTargets = new Set(\(try literal(titleTTYS ?? ttys))); const screens = []; const failures = [];
        const readTitles = \(includeTitles ? "true" : "false"), readCursor = \(includeCursor ? "true" : "false");
        function checkPermission(error) {
          if (Number(error.errorNumber || error.number) === -1743 || String(error).includes('-1743')) throw error;
        }
        function recordFailure(tty, error) {
          checkPermission(error);
          failures.push({tty:tty, message:String(error)});
        }
        if (!app.running()) throw Error('Terminal 앱을 먼저 실행해주세요.');
        if (!allowed.size) return JSON.stringify({screens:screens, failures:failures});
        // Terminal evaluates the TTY predicate in one Apple event. Do not walk
        // every unrelated tab, or cache a tab index across reads. Returned
        // specifiers are checked against the requested TTY again below.
        function batch() {
          const ids = app.windows.id();
          const ttys = Array.from(allowed);
          // JXA rejects an _or containing fewer than two clauses.
          const predicate = ttys.length === 1 ? {tty:ttys[0]} : {_or:ttys.map(tty => ({tty:tty}))};
          const groups = app.windows.tabs.whose(predicate)();
          const selected = readTitles || readCursor ? app.windows.selectedTab.tty() : null;
          const names = readTitles ? app.windows.name() : null;
          const after = app.windows.id();
          if (!Array.isArray(ids) || !Array.isArray(groups) || !Array.isArray(after) || ids.length !== groups.length
              || (readTitles || readCursor) && (!Array.isArray(selected) || ids.length !== selected.length)
              || readTitles && (!Array.isArray(names) || ids.length !== names.length)
              || JSON.stringify(ids) !== JSON.stringify(after)
              || groups.some(tabs => !Array.isArray(tabs))) throw Error('Terminal window list changed');
          const remaining = new Set(allowed), result = {screens:[], failures:[]};
          for (let index = 0; index < groups.length; index++) for (const tab of groups[index]) {
            let tty = null;
            try {
              tty = tab.tty();
              if (!remaining.has(tty)) continue;
              let title = null;
              if (readTitles && titleTargets.has(tty)) {
                try { title = String(tab.customTitle() || '').trim() || null; } catch (error) { checkPermission(error); }
                if (!title && selected[index] === tty) title = String(names[index] || '').trim() || null;
              }
              let cursorWindow = null;
              try {
                if (readCursor && selected[index] === tty && tab.selected()) {
                  const window = app.windows.byId(ids[index]);
                  if (window.selectedTab().tty() === tty) cursorWindow = {windowID:Number(ids[index]), title:String(window.name())};
                }
              } catch (error) { checkPermission(error); }
              result.screens.push({tty:tty, contents:tab.contents(), title:title, cursorWindow:cursorWindow});
              remaining.delete(tty);
            } catch (error) {
              checkPermission(error); result.failures.push({tty:tty, message:String(error)});
            }
          }
          return result;
        }
        try { return JSON.stringify(batch()); } catch (error) { checkPermission(error); }
        // A closing/reordered window or a host without collection predicates
        // uses the original per-window reader. Never hide Automation denial.
        screenWindows: for (const window of app.windows()) {
          let tabs;
          try { tabs = window.tabs(); } catch (error) { recordFailure(null, error); continue; }
          for (const tab of tabs) {
            let tty = null;
            try {
              tty = tab.tty();
              if (!allowed.has(tty)) continue;
              // A tab has customTitle, not name. Window name belongs only to its selected tab.
              let title = null;
              if (readTitles && titleTargets.has(tty)) {
                try { title = String(tab.customTitle() || '').trim() || null; } catch (_) {}
                if (!title) try {
                  if (tabs.length === 1 || tab.selected()) title = String(window.name() || '').trim() || null;
                } catch (_) {}
              }
              let cursorWindow = null;
              try { if (readCursor && tab.selected()) cursorWindow = {windowID:Number(window.id()), title:String(window.name())}; } catch (_) {}
              screens.push({tty:tty, contents:tab.contents(), title:title, cursorWindow:cursorWindow});
              allowed.delete(tty);
              if (!allowed.size) break screenWindows;
            } catch (error) { recordFailure(tty, error); }
          }
        }
        return JSON.stringify({screens:screens, failures:failures});
        })();
        """
    }
    public static func reveal(tty: String) throws -> TerminalWindowBounds? {
        let owner = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first?.processIdentifier
        let output = try javascript(revealScript(tty: tty))
        struct Revealed: Decodable { var windowID: UInt32? }
        let revealed = try JSONDecoder().decode(Revealed.self, from: Data(output.utf8))
        // Revealing is complete even when a virtual/closing window has no
        // visible Quartz frame. Never ask Terminal to measure itself for a
        // decorative marker, and never treat marker failure as an open failure.
        guard let owner, let windowID = revealed.windowID,
              NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first?.processIdentifier == owner,
              let frame = TerminalCursorReader.visibleWindowBounds(TerminalCursorReader.windowInfo(windowID: windowID), windowID: windowID, ownerPID: owner) else { return nil }
        return TerminalWindowBounds(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)
    }
    public static func revealScript(tty: String) throws -> String {
        let value = try literal(tty)
        return """
        (() => {
        const app = Application('com.apple.Terminal');
        function ignoreClosed(error) {
          if (Number(error.errorNumber || error.number) === -1743 || String(error).includes('-1743')) throw error;
        }
        if (app.running()) for (const window of app.windows()) {
          let tabs;
          try { tabs = window.tabs(); } catch (error) { ignoreClosed(error); continue; }
          for (const tab of tabs) {
            let tty;
            try { tty = tab.tty(); } catch (error) { ignoreClosed(error); continue; }
            if (tty !== \(value)) continue;
            window.miniaturized = false;
            window.selectedTab = tab;
            window.index = 1;
            app.activate();
            let id = null;
            try { const value = Number(window.id()); if (Number.isSafeInteger(value) && value > 0 && value <= 4294967295) id = value; } catch (_) {}
            return JSON.stringify({windowID:id});
          }
        }
        throw Error('대상 터미널이 닫혔습니다. 목록을 새로고침해주세요.');
        })();
        """
    }
    private static func agyProcessIsForeground(pid: Int32, started: String, tty: String) -> Bool {
        guard let records = try? ProcessDiscovery.read(pid: pid) else { return false }
        let expectedStarted = started.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return records.contains { record in
            record.pid == pid &&
                record.agent == .agy &&
                "/dev/" + record.tty == tty &&
                record.isForeground &&
                record.started.split(whereSeparator: \.isWhitespace).joined(separator: " ") == expectedStarted
        }
    }

    @discardableResult public static func approve(tty: String, expectedScreen: String, agent: AgentKind) throws -> TerminalDelivery {
        try approve(tty: tty, expectedScreen: expectedScreen, agent: agent, permit: nil, fencedLease: nil, agyLease: nil, sourcePID: nil, sourceStarted: nil)
    }
    fileprivate static func approve(tty: String, expectedScreen: String, agent: AgentKind, permit: TerminalApprovalPermit?, fencedLease: FencedCodexApprovalLease? = nil, agyLease: AgyApprovalLease? = nil, sourcePID: Int32? = nil, sourceStarted: String? = nil) throws -> TerminalDelivery {
        if let fencedLease, !fencedLease.isValid() { return .screenChanged }
        if agent == .agy {
            guard permit != nil, let agyLease, agyLease.isValid() else { return .screenChanged }
            guard let sourcePID, sourcePID > 0, let sourceStarted, !sourceStarted.isEmpty,
                  agyProcessIsForeground(pid: sourcePID, started: sourceStarted, tty: tty) else { return .agentMissing }
        }
        if NativeKeyboardActivity.live.hasPriority(terminal: .terminal, tty: tty) { return .inputHeld }
        let script = try approvalScript(tty: tty, expectedScreen: expectedScreen, agent: agent, permit: permit, serverVerifiedCodex: fencedLease != nil, fencedLease: fencedLease, agyLease: agyLease, sourcePID: sourcePID, sourceStarted: sourceStarted)
        if let fencedLease, !fencedLease.isValid() { return .screenChanged }
        if agent == .agy {
            guard let agyLease, agyLease.isValid() else { return .screenChanged }
            guard let sourcePID, let sourceStarted,
                  agyProcessIsForeground(pid: sourcePID, started: sourceStarted, tty: tty) else { return .agentMissing }
        }
        let result = try javascript(script)
        guard let delivery = TerminalDelivery(rawValue: result) else { throw AppError.message("승인 입력의 전달 결과를 확인하지 못했습니다.") }
        if delivery == .inputHeld { NativeKeyboardActivity.live.holdCounts.record(.scriptGuard) }
        return delivery
    }

    public static func approvalScript(tty: String, expectedScreen: String, agent: AgentKind) throws -> String {
        try approvalScript(tty: tty, expectedScreen: expectedScreen, agent: agent, permit: nil, serverVerifiedCodex: false, fencedLease: nil, agyLease: nil, sourcePID: nil, sourceStarted: nil)
    }
    package static func approvalScript(tty: String, expectedScreen: String, agent: AgentKind, permit: TerminalApprovalPermit?, serverVerifiedCodex: Bool = false, fencedLease: FencedCodexApprovalLease? = nil, agyLease: AgyApprovalLease? = nil, sourcePID: Int32? = nil, sourceStarted: String? = nil) throws -> String {
        if agent == .agy, permit == nil {
            throw AppError.message("agy 승인 허가가 필요합니다.")
        }
        if agent == .agy {
            guard let sourcePID, sourcePID > 0, let sourceStarted, !sourceStarted.isEmpty else {
                throw AppError.message("agy 대상 프로세스 정보가 필요합니다.")
            }
        }
        var target = try AutomationScript.dialogData(tty: tty, expectedScreen: expectedScreen, agent: agent, permit: permit, serverVerifiedCodex: serverVerifiedCodex, fencedLease: fencedLease, agyLease: agyLease)
        if agent == .agy, let sourcePID, let sourceStarted {
            target["agySourcePID"] = Int(sourcePID)
            target["agySourceStarted"] = sourceStarted
        }
        let data = try literal(target)
        return """
        (() => {
        const app = Application('com.apple.Terminal'); const target = \(data);
        \(AutomationScript.terminalTypingGuard)
        \(TerminalProfileScriptQueries.inputTabs)
        \(AutomationScript.approvalDialog)
        function agyForegroundMatches() {
          if (target.agent !== 'agy') return true;
          if (!Number.isSafeInteger(target.agySourcePID) || target.agySourcePID <= 0 || typeof target.agySourceStarted !== 'string' || !target.agySourceStarted) return false;
          try {
            ObjC.import('Foundation');
            const task = $.NSTask.alloc.init;
            task.launchPath = '/bin/ps';
            task.arguments = ['-p', String(target.agySourcePID), '-o', 'pid=,tty=,pgid=,tpgid=,lstart=,comm='];
            task.environment = {LC_ALL: 'C', LANG: 'C'};
            const outPipe = $.NSPipe.pipe;
            task.standardOutput = outPipe;
            task.standardError = $.NSPipe.pipe;
            task.launch;
            task.waitUntilExit;
            if (Number(task.terminationStatus) !== 0) return false;
            const data = outPipe.fileHandleForReading.readDataToEndOfFile;
            const text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding)) || '';
            const rows = String(text).split(/\\r?\\n/).map(s => s.trim()).filter(Boolean);
            if (rows.length !== 1) return false;
            const parts = rows[0].split(/\\s+/);
            if (parts.length < 10) return false;
            const pid = Number(parts[0]), tty = parts[1], pgid = Number(parts[2]), tpgid = Number(parts[3]);
            const started = parts.slice(4, 9).join(' ');
            const comm = parts.slice(9).join(' ');
            const expectedStarted = target.agySourceStarted.trim().replace(/\\s+/g, ' ');
            const isAgy = comm === 'agy' || comm.endsWith('/agy');
            return isAgy && pid === target.agySourcePID && ('/dev/' + tty) === target.tty && pgid > 0 && pgid === tpgid && started === expectedStarted;
          } catch (_) { return false; }
        }
        function skipClosed(read) {
          try { return read(); } catch (error) {
            if ([-1743, -1744].includes(Number(error.errorNumber || error.number)) || String(error).includes('-1743')) throw error;
            return null;
          }
        }
        function approveTab(tab) {
          if (skipClosed(() => tab.tty()) !== target.tty) return 'missingTarget';
          if (!tab.processes().some(p => p.toLowerCase().includes(target.agent))) return 'agentMissing';
          if (inputHeld(target.tty)) return 'inputHeld';
          if (tab.tty() !== target.tty || activeDialog(tab.contents()) !== normalize(target.dialog)) return 'screenChanged';
          if (!agyForegroundMatches()) return 'agentMissing';
          // The user may have started typing while Terminal read the dialog.
          if (inputHeld(target.tty)) return 'inputHeld';
          \(AutomationScript.consumeApprovalPermit)
          app.doScript('', {in:tab});
          return 'sent';
        }
        if (!app.running()) return 'missingTarget';
        const matches = inputTabs(target.tty, true);
        return matches.length === 1 ? approveTab(matches[0]) : 'missingTarget';
        })();
        """
    }

    public static func resume(tty: String, region: String, text: String) throws -> ResumeDelivery {
        let result = try AutomationScript.run(resumeScript(tty: tty, region: region, text: text), app: "Terminal", denied: .permissionDenied, timeout: 40)
        guard let delivery = ResumeDelivery(rawValue: result) else { throw AppError.message("이어서 진행 요청의 전달 결과를 확인하지 못했습니다.") }
        return delivery
    }

    public static func resumeScript(tty: String, region: String, text: String) throws -> String {
        let body = CodexResumeCheck.agent(in: region) == .codex ? RemoteTerminalInput.bracketedPaste(text) : text
        let data = try literal(["tty": tty, "region": region, "text": text, "body": body])
        return """
        (() => {
        const app = Application('com.apple.Terminal'); const target = \(data);
        \(AutomationScript.terminalSelectionGuard)
        \(CodexResumeScript.functions)
        function skipClosed(read) {
          try { return read(); } catch (error) {
            if (Number(error.errorNumber || error.number) === -1743 || String(error).includes('-1743')) throw error;
            return null;
          }
        }
        const text = String(target.text).normalize('NFC');
        if (app.running()) for (const window of app.windows()) for (const tab of skipClosed(() => window.tabs()) || []) {
          if (skipClosed(() => tab.tty()) !== target.tty) continue;
          const before = resumeRows(tab.contents());
          if (!resumeReady(before, target.region, text)) return 'screenChanged';
          if (!tab.processes().some(p => p.toLowerCase().includes(resumeAgent(target.region)))) return 'agentMissing';
          if (!preservesSelection(target.tty)) return 'screenChanged';
          app.doScript(String(target.body).normalize('NFC'), {in:tab});
          const state = awaitTypedState(() => tab.contents(), before, target.region, text);
          if (state === 'draft') return submitDraft(() => tab.contents(), () => {
            if (!tab.processes().some(p => p.toLowerCase().includes(resumeAgent(target.region)))) return false;
            if (!preservesSelection(target.tty)) return false;
            app.doScript('', {in:tab}); return true;
          }, before, target.region, text, resumeFooter(before));
          return state === 'submitted' ? 'sent' : 'typed';
        }
        return 'missingTarget';
        })();
        """
    }
}
