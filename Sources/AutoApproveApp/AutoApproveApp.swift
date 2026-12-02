import SwiftUI
import AppKit
import Combine
import AutoApproveCore

@MainActor final class AppContainer: ObservableObject {
    let engine: ApprovalEngine?
    let notifications: QuestionNotifications?
    let sessionProfiles: SessionProfilesController?
    let error: String?
    init() {
        do {
            let engine = try ApprovalEngine(isolateByDefault: true)
            engine.finishLANUpdate = { NSApp.terminate(nil) }
            try engine.start(webByDefault: true)
            engine.upgradeClaudeHooks(executable: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/autoapprove").path)
            self.engine = engine; self.error = nil
            self.notifications = QuestionNotifications(engine: engine)
            self.sessionProfiles = SessionProfilesController(engine: engine)
            // Logout, restart and the Dock's Quit end here too; the Mac gets its normal sleep back.
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { engine.stop() }
            }
        } catch { self.engine = nil; self.notifications = nil; self.sessionProfiles=nil; self.error = error.localizedDescription }
    }
}

@main struct AutoApproveApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var container = AppContainer()
    var body: some Scene {
        Window("AutoApprove", id: "main") {
            if let engine = container.engine, let notifications = container.notifications {
                SessionWindow(engine: engine, notifications: notifications)
            } else {
                ContentUnavailableView {
                    Label("앱을 시작하지 못했습니다", systemImage: "exclamationmark.triangle")
                        .help(container.error ?? "앱을 다시 실행해주세요.")
                } description: { Text(container.error ?? "앱을 다시 실행해주세요.") }
                .frame(minWidth: 560, minHeight: 320)
            }
        }
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)
        .commands { AppCommands(connectionsAvailable: container.engine != nil) }

        Window("승인 내역", id: "history") {
            if let engine = container.engine { AuditHistoryWindow(engine: engine) }
        }.defaultSize(width: 1040, height: 700).windowResizability(.contentMinSize).commandsRemoved()

        Window("세션 프로필", id: "profiles") {
            if let controller=container.sessionProfiles {SessionProfilesWindow(controller:controller)}
        }.defaultSize(width:860,height:640).windowResizability(.contentMinSize).commandsRemoved()

        Window("세션 그룹", id: "session-groups") {
            if let engine = container.engine { SessionGroupsWindow(engine: engine) }
        }.defaultSize(width:860,height:640).windowResizability(.contentMinSize).commandsRemoved()

        WindowGroup("대화 그래프", id: "session-group-graph", for: UUID.self) { $groupID in
            if let engine = container.engine, let groupID {
                SessionGroupConversationGraph(groupID: groupID, engine: engine)
            }
        }.defaultSize(width: 1040, height: 680).windowResizability(.contentMinSize).commandsRemoved()

        Window("계정·로그인", id: "accounts") {
            if let engine=container.engine {CodexAccountsWindow(engine:engine)}
        }.windowResizability(.contentSize).commandsRemoved()

        Window("연결 설정", id: "settings") {
            if let engine = container.engine, let notifications = container.notifications {
                ConnectionSettings(engine: engine, notifications: notifications)
            }
        }.windowResizability(.contentSize).commandsRemoved()

        Window("AutoApprove 업데이트", id: "updates") {
            if let engine = container.engine { AppUpdatesView(model: engine.appUpdates) }
        }.windowResizability(.contentSize).commandsRemoved()

        Window("AutoApprove 도움말", id: "help") {
            HelpWindow(connectionsAvailable: container.engine != nil)
        }.defaultSize(width: 620, height: 660).windowResizability(.contentMinSize).commandsRemoved()

        MenuBarExtra {
            if let engine = container.engine { StatusMenu(engine: engine) }
            else {
                Text(container.error ?? "연결 오류")
                Divider()
                SupportMenuItems()
                Divider()
                Button("종료") { NSApp.terminate(nil) }.help(AppHelp.quit)
            }
        } label: {
            if let engine = container.engine { StatusMenuLabel(engine: engine) }
            else { Image(systemName: "exclamationmark.bubble").help(container.error ?? "AutoApprove를 시작하지 못했습니다. 메뉴에서 오류를 확인하세요.") }
        }
    }
}

private struct StatusMenuLabel: View {
    @StateObject private var state: StatusMenuSummary
    init(engine: ApprovalEngine) { _state = StateObject(wrappedValue: StatusMenuSummary(engine: engine)) }
    var body: some View {
        let value = state.value, count = value.attention
        Label(count > 0 ? "\(count)" : "", systemImage: value.paused ? "pause.circle" : "checkmark.bubble")
            .help("AutoApprove\(value.paused ? " · 자동 승인 일시정지" : "") · 대기 중 \(value.idle)개 · 응답 필요 \(count)개\n눌러서 관리 창·승인 내역을 열거나 자동 승인을 일시정지합니다.")
    }
}

@MainActor private final class StatusMenuSummary: ObservableObject {
    struct Value: Equatable {
        let paused: Bool, idle: Int, attention: Int
        init(_ snapshot: EngineSnapshot) { paused = snapshot.paused; idle = snapshot.idleCount; attention = snapshot.attentionCount }
    }
    @Published private(set) var value: Value
    private var subscription: AnyCancellable?
    init(engine: ApprovalEngine) {
        value = Value(engine.snapshot)
        subscription = engine.presentationUpdates.map(Value.init).removeDuplicates().dropFirst().sink { [weak self] in self?.value = $0 }
    }
}

private struct StatusMenu: View {
    let engine: ApprovalEngine
    @StateObject private var state: MenuState
    init(engine: ApprovalEngine) {
        self.engine = engine
        _state = StateObject(wrappedValue: MenuState(engine))
    }
    @MainActor private final class MenuState: ObservableObject {
        struct Summary: Equatable {
            let active, automatic, working, idle, monitoring, attention: Int
            let paused, holding: Bool
            let events: [AuditEvent]
            init(_ snapshot: EngineSnapshot) {
                let sessions = snapshot.sessions.filter { $0.phase != .ended }
                active = sessions.count
                automatic = sessions.filter { $0.automatic && $0.canApprove }.count
                working = sessions.filter { $0.phase == .working }.count
                idle = snapshot.idleCount
                monitoring = snapshot.monitoringCount
                attention = snapshot.attentionCount
                paused = snapshot.paused
                holding = snapshot.keepAwake?.phase == .holding
                events = Array(snapshot.events.prefix(3))
            }
        }
        @Published var summary: Summary
        private var subscription: AnyCancellable?
        init(_ engine: ApprovalEngine) {
            summary = Summary(engine.snapshot)
            subscription = engine.presentationUpdates.map(Summary.init).removeDuplicates().dropFirst()
                .sink { [weak self] in self?.summary = $0 }
        }
    }
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        let summary = state.summary
        Text("세션 \(summary.active)개 · 자동 승인 \(summary.automatic)개")
        Text("대기 중 \(summary.idle)개 · 작업 중 \(summary.working)개")
        if summary.monitoring > 0 {
            Text("대기 중인 세션 중 모니터링 \(summary.monitoring)개")
                .help("다음 지시를 받을 수 있지만 백그라운드 작업이 남아 있는 세션입니다.")
        }
        Text("응답 필요 \(summary.attention)건")
        if summary.paused { Text("자동 승인 일시정지됨") }
        if summary.holding { Text("앱 실행 중 잠자기·자동 화면 꺼짐 방지") }
        Divider()
        Button("관리 창 열기") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
            .keyboardShortcut("o")
            .help("실행 중인 세션의 상태와 자동 승인 설정을 확인합니다. ⌘O")
        Button("승인 내역 보기") { openWindow(id: "history"); NSApp.activate(ignoringOtherApps: true) }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .help(AppHelp.history)
        Button("연결 설정…") { openWindow(id: "settings"); NSApp.activate(ignoringOtherApps: true) }
            .help(AppHelp.connections)
        Button("업데이트…") { openWindow(id: "updates"); NSApp.activate(ignoringOtherApps: true) }
            .help("GitHub 새 버전 확인과 자동 업데이트를 설정합니다.")
        Button("계정·로그인…") {openWindow(id:"accounts");NSApp.activate(ignoringOtherApps:true)}
            .help("이 Mac의 Codex 로그인과 서버·세션 연결을 확인합니다. ⌘⇧L")
        Button("세션 프로필…") {openWindow(id:"profiles");NSApp.activate(ignoringOtherApps:true)}
            .help("창별 Codex·Claude Code 대화를 여러 프로필 파일로 저장하고 다시 엽니다.")
        Button(summary.paused ? "자동 승인 재개" : "자동 승인 일시정지") { try? engine.setPaused(!engine.snapshot.paused) }
            .help(AppHelp.pause(summary.paused))
        Divider()
        ForEach(summary.events) { event in
            Text("\(event.outcome) · \(event.summary.replacingOccurrences(of: "\n", with: " ").prefix(48))")
        }
        Divider()
        SupportMenuItems()
        Divider()
        Button("AutoApprove 종료") { engine.stop(); NSApp.terminate(nil) }.keyboardShortcut("q")
            .help(AppHelp.quit)
    }
}

private struct SupportMenuItems: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("AutoApprove 도움말") { openWindow(id: "help"); NSApp.activate(ignoringOtherApps: true) }
            .help(AppHelp.guide)
        Button("AutoApprove 정보 · \(AppInformation.version)") { AppInformation.showAbout() }
            .help("현재 앱의 버전과 빌드 번호를 확인합니다.")
    }
}
