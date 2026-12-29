import AppKit
import CoreGraphics
import Foundation

package final class KeyboardActivitySampler: @unchecked Sendable {
    package struct Sample: Sendable {
        let idle: TimeInterval
        let flags: CGEventFlags
        let bundle: String?
        let backgroundBundles: Set<String>
        package init(idle: TimeInterval, flags: CGEventFlags, bundle: String?, backgroundBundles: Set<String> = []) {
            self.idle = idle; self.flags = flags; self.bundle = bundle; self.backgroundBundles = backgroundBundles
        }

        /// A foreground GUI process can have a PID without a bundle ID (e.g. a
        /// standalone emulator). Only release hosts whose every instance is behind it.
        package static func withoutBundle(frontPID: pid_t?, instances: (String) -> [(pid: pid_t, active: Bool, hidden: Bool)]) -> Self {
            let background = [ScreenHost.terminal.bundleID, ScreenHost.iterm.bundleID].filter { bundle in
                let apps = instances(bundle)
                return !apps.isEmpty && apps.allSatisfy { app in
                    guard !app.active, app.pid > 0 else { return false }
                    if let frontPID, frontPID > 0 { return app.pid != frontPID }
                    return app.hidden
                }
            }
            return .init(idle: 0, flags: [], bundle: nil, backgroundBundles: Set(background))
        }
    }
    private let lock = NSCondition()
    private let clock: @Sendable () -> TimeInterval
    private let query: @Sendable () -> Sample
    private var latest: (Sample,TimeInterval)?
    private var active = false
    private var lastDemand: TimeInterval = 0
    package init(clock:@escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, query:@escaping @Sendable () -> Sample) {
        self.clock = clock; self.query = query
    }
    private func freshSample(at now: TimeInterval) -> Sample? {
        latest.flatMap { (0..<0.1).contains(now - $0.1) ? $0.0 : nil }
    }

    package func sample() -> Sample? {
        lock.lock()
        let now = clock()
        lastDemand = now
        let result = freshSample(at: now)
        let start = !active
        active = true
        lock.unlock()
        if start {
            Thread.detachNewThread { [self] in
                Thread.current.name = "AutoApprove keyboard activity"
                Thread.current.qualityOfService = .userInitiated
                while true {
                    let began = clock()
                    let value = autoreleasepool(invoking:query)
                    let keep = lock.withLock {
                        if clock()-lastDemand > 10 { active = false; latest = nil; return false }
                        latest = value.bundle != nil || !value.backgroundBundles.isEmpty ? (value,began) : nil
                        lock.broadcast()
                        return true
                    }
                    if !keep { return }
                    Thread.sleep(forTimeInterval:0.035)
                }
            }
        }
        return result
    }

    // Input workers can briefly wait for a fresh observation after a scheduling
    // gap. The UI thread only reads the cache, and unknown focus still holds input.
    func sampleForInput() -> Sample? {
        if let current = sample() { return current }
        guard !Thread.isMainThread else { return nil }
        let deadline = Date(timeIntervalSinceNow: 0.25)
        lock.lock()
        defer { lock.unlock() }
        while freshSample(at: clock()) == nil {
            if Task.isCancelled || !lock.wait(until: deadline) { return nil }
        }
        return freshSample(at: clock())
    }
}

public struct NativeKeyboardActivity:Sendable {
    /// Process-local counts of target-specific guard decisions. No keystrokes or terminal data are stored.
    package final class HoldCounts: @unchecked Sendable {
        enum Reason: String {
            case writesBlocked = "writes_blocked", samplerNil = "sampler_nil"
            case targetUnavailable = "target_tty_unavailable", targetBusy = "target_tty_busy"
            case activeTarget = "active_target", scriptGuard = "jxa_guard"
        }
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        package var snapshot: [String: Int] { lock.withLock { counts } }
        func record(_ reason: Reason) {
            lock.withLock { counts[reason.rawValue, default: 0] += 1 }
        }
    }
    package let holdCounts = HoldCounts()
    private var sampler: KeyboardActivitySampler?
    public var idleSeconds:@Sendable()->TimeInterval
    public var modifierFlags:@Sendable()->CGEventFlags
    public var frontmostBundle:@Sendable()->String?
    private var readTarget: @Sendable (TerminalKind) throws -> String?
    public var inputTargetTTY: @Sendable (TerminalKind) -> String? {
        get { let read = readTarget; return { try? read($0) } }
        set { readTarget = newValue }
    }
    public init(idleSeconds:@escaping @Sendable()->TimeInterval,frontmostBundle:@escaping @Sendable()->String?,modifierFlags:@escaping @Sendable()->CGEventFlags = {[]},inputTargetTTY:@escaping @Sendable(TerminalKind)->String? = {_ in nil}) {
        self.modifierFlags = modifierFlags;self.idleSeconds = idleSeconds;self.frontmostBundle = frontmostBundle
        self.readTarget=inputTargetTTY
    }
    public static let inactive = Self(idleSeconds:{.infinity},frontmostBundle:{nil})
    public static let live: Self = {
        let sampler = KeyboardActivitySampler {
            let workspace = NSWorkspace.shared
            let front = workspace.frontmostApplication
            guard let bundle = front?.bundleIdentifier, !bundle.isEmpty else {
                let frontPID = front?.processIdentifier ?? {
                    let active = workspace.runningApplications.filter { $0.isActive && !$0.isTerminated }
                    return active.count == 1 ? active[0].processIdentifier : nil
                }()
                return .withoutBundle(frontPID: frontPID) { id in
                    NSRunningApplication.runningApplications(withBundleIdentifier: id).map {
                        ($0.processIdentifier, $0.isActive, $0.isHidden)
                    }
                }
            }
            guard Self.keyboardHost(bundle, matches: .tmux) else {
                return .init(idle: 0, flags: [], bundle: bundle)
            }
            let down = CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:.keyDown)
            let up = CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:.keyUp)
            return .init(idle:min(down,up),flags:CGEventSource.flagsState(.hidSystemState),bundle:bundle)
        }
        return Self(sampler: sampler, inputTargetTTY: { kind in
            guard kind == .terminal else {return nil}
            return try TerminalAppleEvents.keyboardTargetTTY()
        })
    }()

    package init(sampler: KeyboardActivitySampler, inputTargetTTY: @escaping @Sendable (TerminalKind) throws -> String?) {
        self.init(idleSeconds: { sampler.sample()?.idle ?? 0 }, frontmostBundle: { sampler.sample()?.bundle },
                  modifierFlags: { sampler.sample()?.flags ?? [] })
        self.readTarget = inputTargetTTY
        self.sampler = sampler
    }
    func prepare(_ terminal:TerminalKind) {
        guard ![.pty,.claudeBackground,.unknown].contains(terminal) else { return }
        _ = sampler?.sample()
    }

    func waitForSample(_ terminal:TerminalKind) async {
        guard let sampler, ![.pty,.claudeBackground,.unknown].contains(terminal) else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        while sampler.sample() == nil && ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled {
            try? await Task.sleep(for:.milliseconds(8))
        }
    }
    /// A recent keyboard event counts as an exit signal only when the
    /// foreground application and its verified input TTY match this session.
    /// An unavailable focus sample leaves the existing recovery policy in force.
    func recentExitInput(terminal: TerminalKind, tty: String) async -> Bool {
        await waitForSample(terminal)
        guard let bundle = frontmostBundle(), Self.keyboardHost(bundle, matches: terminal) else { return false }
        let idle = idleSeconds()
        guard idle.isFinite, (0..<5).contains(idle) else { return false }
        let activeTTY: String?
        if terminal == .iterm, sampler != nil {
            let script = """
            (() => {
              const app = Application('com.googlecode.iterm2');
              if (!app.running() || !app.frontmost()) return '';
              const tty = app.currentWindow().currentSession().tty();
              return app.frontmost() && app.currentWindow().currentSession().tty() === tty ? tty : '';
            })()
            """
            activeTTY = try? AutomationScript.run(script, app: "iTerm2", denied: .automationDenied("iTerm2"), timeout: 0.8, readOnly: true)
        } else { activeTTY = inputTargetTTY(terminal) }
        return activeTTY == tty && frontmostBundle() == bundle
    }

    /// Server callbacks do not write to Terminal. A fresh focus observation
    /// can exclude it even if an unrelated Apple event has timed out.
    func confirmedBackground(_ terminal: TerminalKind) -> Bool {
        guard let sample = sampler?.sample(), let id = ScreenHost(kind: terminal)?.bundleID else { return false }
        if let bundle = sample.bundle { return !bundle.isEmpty && !Self.keyboardHost(bundle, matches: terminal) }
        return sample.backgroundBundles.contains(id)
    }

    public func hasPriority(terminal:TerminalKind,tty:String) -> Bool {
        if sampler != nil && AutomationIPC.shared.blocksWrites(terminal.title) {
            holdCounts.record(.writesBlocked)
            return true
        }
        guard ![.pty,.claudeBackground,.unknown].contains(terminal) else { return false }
        if let sampler {
            guard let sample = sampler.sampleForInput() else {
                holdCounts.record(.samplerNil)
                return true
            }
            guard Self.hasPriority(sample: sample, terminal: terminal) else { return false }
        } else if !hasPriority(terminal: terminal) { return false }
        let active: String?
        do { active = try readTarget(terminal) }
        catch AutomationIPC.Failure.busy {
            holdCounts.record(.targetBusy)
            return true
        } catch { active = nil }
        guard let active, active.hasPrefix("/dev/") else {
            holdCounts.record(.targetUnavailable)
            return true
        }
        if let sampler, sampler.sampleForInput() == nil {
            holdCounts.record(.samplerNil)
            return true
        }
        if active == tty { holdCounts.record(.activeTarget) }
        return active == tty
    }
    public func hasPriority(terminal:TerminalKind) -> Bool {
        guard ![.pty,.claudeBackground,.unknown].contains(terminal) else {return false}
        if sampler != nil && AutomationIPC.shared.blocksWrites(terminal.title) { return true }
        let sample = sampler?.sampleForInput()
        if sampler != nil && sample == nil { return true }
        if let sample { return Self.hasPriority(sample: sample, terminal: terminal) }
        guard let bundle = frontmostBundle(), Self.keyboardHost(bundle, matches: terminal) else { return false }
        let idle = idleSeconds()
        return !modifierFlags().intersection([.maskShift,.maskControl,.maskAlternate,.maskCommand]).isEmpty || (idle.isFinite && idle >= 0 && idle < 1.5)
    }

    package static func hasPriority(sample: KeyboardActivitySampler.Sample, terminal: TerminalKind) -> Bool {
        if let id = ScreenHost(kind: terminal)?.bundleID, sample.backgroundBundles.contains(id) { return false }
        guard let bundle = sample.bundle else { return true }
        guard keyboardHost(bundle, matches: terminal) else { return false }
        guard sample.idle.isFinite, sample.idle >= 0 else { return true }
        return sample.idle < 1.5 || !sample.flags.intersection([.maskShift,.maskControl,.maskAlternate,.maskCommand]).isEmpty
    }

    private static func keyboardHost(_ bundle: String, matches terminal: TerminalKind) -> Bool {
        switch terminal {
        case .terminal:return bundle == ScreenHost.terminal.bundleID
        case .iterm:return bundle == ScreenHost.iterm.bundleID
        case .orca:return bundle == ScreenHost.orca.bundleID
        case .vscode:return VSCodeWindowAdapter.supportsBundle(bundle)
        case .tmux:return [ScreenHost.terminal.bundleID,ScreenHost.iterm.bundleID,ScreenHost.orca.bundleID].contains(bundle) || VSCodeWindowAdapter.supportsBundle(bundle)
        default:return false
        }
    }
}
