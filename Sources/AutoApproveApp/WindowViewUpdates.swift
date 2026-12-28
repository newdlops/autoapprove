import AppKit
import Combine
import SwiftUI
import AutoApproveCore

/// Gates view invalidation only. Models, approvals, notifications and networking
/// keep running, and the view reads their live values on the next visible frame.
@MainActor final class WindowViewUpdates: ObservableObject {
    @Published private(set) var isVisible = false
    private var modelSessions: [SessionGroupLiveSession] = []
    private var settings: [String: SessionGroupModelSettings] = [:]

    private var modelRequest = UUID()
    private weak var modelEngine: ApprovalEngine?

    @discardableResult
    func refreshModels(_ engine: ApprovalEngine, sessions: [SessionGroupLiveSession]? = nil) async -> [SessionGroupLiveSession] {
        modelEngine = engine
        let request = UUID()
        modelRequest = request
        let observed: [SessionGroupLiveSession]
        do { observed = try await engine.modelDisplaySessions(sessions) }
        catch { return [] }
        var values = await engine.displayModelSettings(observed)
        // A concurrent list refresh may supersede the display update, but the
        // settings sheet still needs the identities from its own observation.
        guard !Task.isCancelled, request == modelRequest else { return observed }
        for session in engine.snapshot.sessions where session.phase == .ended && values[session.id] == nil {
            values[session.id] = settings[session.id]
        }
        if settings != values || !modelSessions.elementsEqual(observed, by: { $0.hasSamePresentation(as: $1) }) {
            objectWillChange.send()
            modelSessions = observed
            settings = values
        }
        return observed
    }

    struct PositionTarget: Hashable {
        let id: String
        let host: TerminalKind
        let tty: String

        init?(_ session: AgentSession) {
            guard session.phase != .ended, [.terminal, .iterm].contains(session.terminal) else { return nil }
            id = session.id
            host = session.terminal
            tty = session.tty
        }
    }

    private var positions: [PositionTarget: TerminalListPosition] = [:]

    func position(_ session: AgentSession) -> TerminalListPosition? {
        PositionTarget(session).flatMap { positions[$0] }
    }

    func observePositions(_ targets: Set<PositionTarget>) async {
        guard !targets.isEmpty else { return }
        let hosts = Set(targets.map(\.host))
        while !Task.isCancelled {
            let work = Task.detached(priority: .utility) {
                var values: [PositionTarget: TerminalListPosition] = [:]
                for host in hosts {
                    try Task.checkCancellation()
                    let observed = (try? TerminalListPosition.read(host)) ?? [:]
                    for target in targets where target.host == host { values[target] = observed[target.tty] }
                }
                return values
            }
            guard let values = try? await withTaskCancellationHandler(operation: { try await work.value },
                                                                      onCancel: { work.cancel() }),
                  !Task.isCancelled else { return }
            if positions != values {
                objectWillChange.send()
                positions = values
            }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }

    func observeModels(_ engine: ApprovalEngine) async {
        modelEngine = engine
        let updates = engine.screenModelChanges.sink { [weak self] in self?.objectWillChange.send() }
        defer { updates.cancel() }
        while !Task.isCancelled {
            await refreshModels(engine)
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }

    func displayValue(_ id: String) -> SessionGroupModelSettings? {
        guard let screen = modelEngine?.recentScreenModel(id) else { return settings[id] }
        return settings[id]?.mergingDisplay(screen) ?? screen
    }

    static func currentSetting(_ values: [String?], expectedCount: Int) -> String? {
        guard expectedCount > 0, values.count == expectedCount, !values.contains(nil) else { return nil }
        let known = Set(values.compactMap { $0 })
        return known.count == 1 ? known.first : "여러 값"
    }

    func speedTitle(_ sessionID: String) -> String? {
        let raw = displayValue(sessionID)?.serviceTier
        return raw.flatMap { CodexProcessingSpeed(rawValue: $0 == "fast" ? "priority" : $0)?.title } ?? raw
    }

    func compactModelLabel(_ session: AgentSession) -> String {
        let agent = session.agent
        let value = displayValue(session.id)
        if value == nil && session.phase == .ended { return "종료 전 설정 기록 없음" }
        let speed = speedTitle(session.id)
        return [value?.model ?? "모델 미확인", value?.reasoningEffort ?? "추론 미확인", speed ?? (agent != .agy ? "속도 미확인" : "속도 —")].joined(separator: " · ")
    }

    func modelLabel(_ sessionID: String?) -> String {
        let value = sessionID.flatMap { displayValue($0) }
        return (value?.model ?? "모델 미확인") + " · 추론 " + (value?.reasoningEffort ?? "미확인")
    }

    func modelLabel(_ session: AgentSession) -> String {
        if settings[session.id] == nil && session.phase == .ended { return "종료 전 설정 기록 없음" }
        let label = modelLabel(session.id)
        guard session.agent != .agy else { return label + " · 속도 설정 미지원" }
        return label + " · 속도 " + (speedTitle(session.id) ?? "미확인")
    }

    func modelLabel(_ member: SessionGroupMember) -> String {
        modelLabel(SessionGroupMatching.match(member, in: modelSessions)?.id)
    }

    private weak var window: NSWindow?
    private var windowID: ObjectIdentifier?
    private var sources: [AnyCancellable] = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var displayObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var refreshScheduled = false
    private var forceRefresh = false
    private var displaySleeping = false

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.displaySleeping = asleep; self?.scheduleRefresh(force: !asleep) }
            }
            displayObservers.append((center, token))
        }
    }

    func observe(_ publishers: [AnyPublisher<Void, Never>]) {
        sources = publishers.map { publisher in
            publisher.sink { [weak self] in
                guard let self, self.isVisible else { return }
                // Window-server occlusion notifications can arrive after
                // orderOut/miniaturize. Do not forward during that short gap.
                guard self.visibleWindow() else { self.scheduleRefresh(); return }
                self.objectWillChange.send()
            }
        }
        scheduleRefresh(force: true)
    }
    func stop() { sources.removeAll(); scheduleRefresh() }

    func attach(_ window: NSWindow?) {
        let id = window.map(ObjectIdentifier.init)
        guard windowID != id || self.window !== window else { return }
        removeObservers(); self.window = window; windowID = id
        if let window {
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
                         NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
                add(center, name, object: window)
            }
            add(center, NSApplication.didHideNotification, object: NSApp)
            add(center, NSApplication.didUnhideNotification, object: NSApp)
        }
        scheduleRefresh(force: true)
    }
    private func add(_ center: NotificationCenter, _ name: Notification.Name, object: AnyObject?) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        observers.append((center, token))
    }
    private func scheduleRefresh(force: Bool = false) {
        forceRefresh = forceRefresh || force
        guard !refreshScheduled else { return }; refreshScheduled = true
        // A probe can attach during SwiftUI layout. Publish after that update,
        // coalescing all visibility notifications in the same run-loop turn.
        DispatchQueue.main.async { [weak self] in self?.refreshVisibility() }
    }
    private func refreshVisibility() {
        refreshScheduled = false
        let visible = visibleWindow()
        let changed = visible != isVisible, forced = forceRefresh
        forceRefresh = false
        if changed { isVisible = visible }
        else if visible && forced { objectWillChange.send() }
    }
    private func visibleWindow() -> Bool {
        !displaySleeping && !NSApp.isHidden && window?.isVisible == true && window?.isMiniaturized == false
            && (window?.occlusionState.contains(.visible) == true || window?.attachedSheet?.isVisible == true)
    }
    private func removeObservers() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }
    deinit { for (center, token) in observers + displayObservers { center.removeObserver(token) } }
}

@MainActor private struct WindowUpdatesProbe: NSViewRepresentable {
    let updates: WindowViewUpdates
    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(); view.moved = { [weak updates] in updates?.attach($0) }; return view
    }
    func updateNSView(_ view: ProbeView, context: Context) { updates.attach(view.window) }
    final class ProbeView: NSView {
        var moved: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); moved?(window) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct AutomationWindowVisibility: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    var automationWindowVisible: Bool {
        get { self[AutomationWindowVisibility.self] }
        set { self[AutomationWindowVisibility.self] = newValue }
    }
}

extension View {
    @MainActor func refreshOnWindowActivation(visible: Bool, refresh: @escaping () -> Void) -> some View {
        onChange(of: visible) { _, visible in if visible { refresh() } }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if visible { refresh() }
            }
    }

    @MainActor func windowUpdates(_ updates: WindowViewUpdates, sources: [ObservableObjectPublisher]) -> some View {
        windowUpdates(updates, sources: sources.map { $0.eraseToAnyPublisher() })
    }
    @MainActor func windowUpdates(_ updates: WindowViewUpdates, sources: [AnyPublisher<Void, Never>]) -> some View {
        environment(\.automationWindowVisible, updates.isVisible)
            .background(WindowUpdatesProbe(updates: updates).frame(width: 0, height: 0).accessibilityHidden(true))
            .onAppear { updates.observe(sources) }
            .onDisappear { updates.stop() }
    }
}

extension Publisher where Failure == Never, Output: Equatable {
    var windowChanges: AnyPublisher<Void, Never> {
        removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
    }
}
