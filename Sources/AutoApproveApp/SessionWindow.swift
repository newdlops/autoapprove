// THESIS: Manage the agent sessions already open in the user's terminals.
// OWN-WORLD: macOS system surfaces, native lists and switches, restrained semantic color.
// STORY: Find a session, see whether it can be controlled, enable approval, return to work.
// FIRST VIEWPORT: toolbar, searchable session list on the left, request and history on the right.
// FORM: The native split view established in the user-approved DESIGN.md; no new visual direction.
import SwiftUI
import AppKit
import Combine
import AutoApproveCore

private enum SessionListSort: String, CaseIterable {
    case manual, project, terminalPosition, client, model, effort, speed

    var title: String {
        switch self {
        case .manual: "사용자 순서"
        case .project: "프로젝트명"
        case .terminalPosition: "터미널 창·탭 순서"
        case .client: "클라이언트"
        case .model: "모델"
        case .effort: "추론 수준"
        case .speed: "속도"
        }
    }

    func arrange(_ sessions: [AgentSession], ascending: Bool,
                 position: (AgentSession) -> TerminalListPosition? = { _ in nil },
                 settings: (String) -> SessionGroupModelSettings?) -> [AgentSession] {
        func sorted<Key>(by key: (AgentSession) -> Key?, less: (Key, Key) -> Bool) -> [AgentSession] {
            sessions.map { (session: $0, value: key($0)) }.sorted { a, b in
                guard let left = a.value else { return false }
                guard let right = b.value else { return true }
                return ascending ? less(left, right) : less(right, left)
            }.map(\.session)
        }
        func precedes(_ lhs: String, _ rhs: String) -> Bool {
            lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
        switch self {
        case .manual: return sessions
        case .terminalPosition: return sorted(by: position, less: <)
        case .project: return sorted(by: { $0.project }, less: precedes)
        case .client: return sorted(by: { $0.agent.title }, less: precedes)
        case .model: return sorted(by: { settings($0.id)?.model }, less: precedes)
        case .effort:
            let levels = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
            return sorted(by: { session in
                settings(session.id)?.reasoningEffort.flatMap { levels.firstIndex(of: $0.lowercased()) }
            }, less: <)
        case .speed:
            let tiers = ["default": 0, "standard": 0, "priority": 1, "fast": 1, "ultrafast": 2]
            return sorted(by: { session in
                settings(session.id)?.serviceTier.flatMap { tiers[$0.lowercased()] }
            }, less: <)
        }
    }
}

@MainActor struct SessionWindow: View {
    let engine: ApprovalEngine
    let notifications: QuestionNotifications
    @StateObject private var viewUpdates = WindowViewUpdates()
    @StateObject private var questionDrafts = QuestionReplyDrafts()
    var openTerminal: (AgentSession, ApprovalEngine) async throws -> Void = TerminalNavigator.open
    @Environment(\.openWindow) private var openWindow
    @State private var selection: Set<String> = []
    @State private var search = ""
    @State private var filter = "전체"
    @State private var error: String?
    @State private var allAutomationResetMessage: String?
    @State private var refreshing = false
    @State private var openingTerminal = false
    @State private var editingSession: AgentSession?
    @State private var renamingTab: AgentSession?
    @State private var previousTabTitles: [String: String] = [:]
    @State private var showing = false
    /// Collapsed group and member rows, kept across launches. Everything starts expanded.
    @AppStorage("sessionListCollapsed") private var collapsedRows = ""
    @AppStorage("sessionListGroupOrder") private var savedGroupOrder = ""
    @AppStorage("sessionListSort") private var sort: SessionListSort = .manual
    @AppStorage("sessionListSortAscending") private var ascending = true
    @AppStorage("sessionListGroupByClient") private var groupByClient = false
    private var manualLayout: Bool { sort == .manual && !groupByClient }
    @State private var confirmingRestart: [String]?
    @State private var confirmingMCP: [String]?
    @State private var restartForMCP = false
    @State private var showingRestartDetails = false
    private var liveQuestionIDs: Set<QuestionReplyKey> {
        Set(engine.snapshot.sessions.filter { $0.phase != .ended }.flatMap { session in
            session.questions.map { QuestionReplyKey(sessionID: session.id, questionID: $0.id) }
        })
    }
    private var selectedUnreadIDs: [String] {
        engine.snapshot.sessions.filter { selection.contains($0.id) }.flatMap { ($0.notices ?? []).filter { !$0.isRead }.map(\.id) }
    }
    private var selectedNotificationKeys: [String] {
        engine.snapshot.sessions.filter { selection.contains($0.id) }.flatMap {
            AttentionRequest.candidates($0, paused: engine.snapshot.paused).map(\.key) + ([$0] + $0.backgroundChildren).compactMap { $0.completion?.id }
        }
    }
    private var disconnectedAutomaticCount: Int { engine.snapshot.sessions.filter(\.automaticWaitingForConnection).count }
    private var workingCount: Int { engine.snapshot.sessions.filter { $0.phase == SessionPhase.working }.count }
    private var visible: [AgentSession] {
        engine.snapshot.sessions.filter { session in
            let match = session.matchesSearch(search)
            let state: Bool
            switch filter {
            case "대기 중": state = session.phase == .idle
            case "자동 승인": state = session.automatic && session.phase != .ended
            case "연결 필요": state = session.agent != .shell && !session.canApprove && session.phase != .ended
            case "확인 필요": state = session.needsReview
            default: state = session.phase != .ended
            }
            return match && state
        }
    }
    private var emptyTitle: String {
        if !search.isEmpty { return "검색 결과가 없습니다" }
        switch filter {
        case "대기 중": return "대기 중인 터미널이 없습니다"
        case "자동 승인": return "자동 승인을 켠 세션이 없습니다"
        case "확인 필요": return "응답이 필요한 요청이 없습니다"
        case "연결 필요": return "연결이 필요한 세션이 없습니다"
        default: return "표시할 세션이 없습니다"
        }
    }
    private var emptyMessage: String {
        if !search.isEmpty { return "다른 검색어나 필터를 사용해보세요." }
        if filter == "자동 승인" { return "전체 목록에서 세션을 연결하고 자동 승인을 켜세요." }
        if filter == "대기 중" { return "실행 중인 Claude Code·Codex 중 다음 지시를 기다리는 세션이 여기에 표시됩니다." }
        if filter != "전체" { return "전체 필터에서 다른 세션을 확인할 수 있습니다." }
        return "Terminal 또는 VS Code에서 Claude Code나 Codex를 실행하면 여기에 나타납니다."
    }
    private var content: some View {
        VStack(spacing: 0) {
            if let allAutomationResetMessage {
                HStack(spacing: 10) {
                    Label(allAutomationResetMessage, systemImage: "checkmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { self.allAutomationResetMessage = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("자동화 초기화 안내 닫기")
                        .help("초기화 결과 안내를 닫습니다.")
                }.font(.callout).padding(.horizontal, 20).padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.08)).accessibilityElement(children: .contain)
            }
            if notifications.authorization == .denied || notifications.error != nil {
                HStack(spacing: 10) {
                    Image(systemName: "bell.slash")
                        .help(notifications.error ?? "질문·작업 완료 알림이 꺼져 있습니다. 알림 설정에서 권한을 확인하세요.")
                    Text(notifications.error ?? "알림이 꺼져 있습니다. 질문과 작업 완료를 놓치지 않도록 알림을 허용해주세요.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("알림 설정") { openWindow(id: "settings") }.help("질문·작업 완료 알림 권한과 시스템 설정을 확인합니다.")
                }.font(.callout).padding(.horizontal, 20).padding(.vertical, 10).background(Color.orange.opacity(0.10))
            }
            if disconnectedAutomaticCount > 0 {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .help("자동 승인을 켰지만 연결이 끊긴 세션이 있습니다. 연결 설정을 확인하세요.")
                    Text("자동 승인을 켠 \(disconnectedAutomaticCount)개 세션이 연결되지 않아 요청을 감지할 수 없습니다.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("연결 설정") { openWindow(id: "settings") }
                        .help(AppHelp.connections)
                }.font(.callout).padding(.horizontal, 20).padding(.vertical, 10).background(Color.orange.opacity(0.10))
            }
            if let progress = engine.snapshot.sessionRestart { restartBanner(progress) }
            if engine.snapshot.paused {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill")
                        .help(AppHelp.pause(true))
                    Text("새 자동 승인을 멈췄습니다. 이미 전달 중인 입력과 터미널 작업은 계속됩니다.")
                    Spacer()
                    Button("재개") { perform { try engine.setPaused(false) } }
                        .help(AppHelp.pause(true))
                }.font(.callout).padding(.horizontal, 20).padding(.vertical, 10).background(Color.orange.opacity(0.10))
            }
            if let error = engine.snapshot.health.discoveryError {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .help("세션을 찾지 못했습니다. 새로고침으로 다시 확인할 수 있습니다.\n" + error)
            }
            if let error = engine.snapshot.health.auditError {
                Label("승인 내역 저장 오류: \(error)", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .help("승인 내역을 저장하지 못해 새 승인 전달을 진행할 수 없습니다.\n" + error)
            }
            if let error = engine.snapshot.health.noticeError {
                Label(error, systemImage: "bell.badge").font(.callout).foregroundStyle(.red)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            HSplitView {
                VStack(spacing: 0) {
                    HStack {
                        Text("세션").font(.title2.weight(.semibold))
                        Text("\(visible.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            .help("현재 검색·필터에 맞는 Claude Code·Codex 세션 수입니다. ⌘ 키를 누르고 클릭하면 여러 세션을 선택할 수 있습니다.")
                        Spacer()
                        sortMenu
                        Picker("세션 필터", selection: $filter) {
                            ForEach(["전체", "대기 중", "자동 승인", "확인 필요", "연결 필요"], id: \.self) { Text($0) }
                        }.labelsHidden().frame(width: 110)
                            .help("대기 중, 자동 승인, 응답 확인, 연결 필요 상태별로 세션을 좁혀 봅니다.")
                    }.padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 12)
                    HStack(spacing: 12) {
                        Button { filter = "대기 중" } label: {
                            Label("대기 중 \(engine.snapshot.idleCount)개", systemImage: "checkmark.circle")
                        }.buttonStyle(.borderless).help("다음 지시를 기다리는 Claude Code·Codex를 봅니다. 백그라운드를 모니터링 중인 \(engine.snapshot.monitoringCount)개도 포함합니다.")
                        Text("작업 중 \(workingCount)개").foregroundStyle(.secondary)
                            .help("현재 작업을 진행 중인 것으로 감지한 Claude Code·Codex 세션 수입니다.")
                        Spacer(minLength: 0)
                    }.font(.caption).padding(.horizontal, 16).padding(.bottom, 12)
                    TextField("프로젝트, 이름, 메모 검색", text: $search)
                        .textFieldStyle(.roundedBorder).padding(.horizontal, 16).padding(.bottom, 12)
                        .accessibilityLabel("세션 검색")
                        .help(AppHelp.search)
                    if !engine.initialDiscoveryComplete && engine.snapshot.sessions.isEmpty {
                        ProgressView("실행 중인 세션을 찾고 있습니다…").frame(maxWidth: .infinity, maxHeight: .infinity)
                            .help("이 Mac에서 실행 중인 Claude Code·Codex 세션과 연결 상태를 확인하고 있습니다.")
                    } else if visible.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: search.isEmpty ? "terminal" : "magnifyingglass").font(.system(size: 30)).foregroundStyle(.secondary)
                                .help(emptyMessage)
                            Text(emptyTitle).font(.headline)
                            Text(emptyMessage)
                                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let rows = sort.arrange(visible, ascending: ascending, position: viewUpdates.position, settings: viewUpdates.displayValue)
                        let tree = SessionListTree.build(rows)
                        let displayed = tree.ungrouped
                        let groupIDs = orderedGroupIDs()
                        let groupsByID = Dictionary(uniqueKeysWithValues: tree.groups.map { ($0.id, $0) })
                        let groups = groupIDs.compactMap { groupsByID[$0] }
                        List(selection: $selection) {
                            if tree.groups.isEmpty {
                                ungroupedRows(displayed)
                            } else {
                                Section("세션 그룹") {
                                    ForEach(groups) { group in
                                        DisclosureGroup(isExpanded: expansion(group.id)) { treeRows(group.roots) } label: {
                                            SessionGroupHeader(group: group, expanded: !collapsed.contains(group.id))
                                        }
                                    }
                                    .onMove(perform: manualLayout ? { offsets, destination in
                                        moveGroups(groups.map(\.id), from: offsets, to: destination)
                                    } : nil)
                                }
                                if !displayed.isEmpty { Section("그룹 밖 세션") { ungroupedRows(displayed) } }
                            }
                        }.listStyle(.inset)
                        .contextMenu(forSelectionType: String.self) { ids in
                            if let session = singleSession(ids) {
                                Button("터미널 열기") { reveal(session) }
                                    .disabled(!session.canReveal || openingTerminal)
                                    .help(AppHelp.reveal(session, opening: openingTerminal))
                                Button("터미널 탭 제목 변경…", systemImage: "pencil") { renamingTab = session }
                                    .disabled(!session.canRenameTerminalTab)
                                    .help("실행 중인 Terminal 또는 iTerm2 탭의 제목을 변경합니다.")
                                Button("이 세션 다시 시작", systemImage: "arrow.triangle.2.circlepath") { confirmingRestart = [session.id] }
                                    .disabled(restartableIDs([session]).isEmpty)
                                    .help("원래 터미널에서 CLI를 종료하고 같은 대화를 다시 엽니다. 작업 중이면 작업이 끝난 뒤 다시 시작합니다.")
                                Button("이 세션 MCP 연결 복구", systemImage: "link") {
                                    requestMCPRecovery([session.id])
                                }.disabled(restartableIDs([session]).isEmpty)
                                Button("표시 이름·메모·색상 편집", systemImage: "pencil") { editingSession = session }
                                    .help("이 세션의 표시 이름, 메모와 식별 색상을 편집합니다.")
                                Button("알림 읽음으로 표시", systemImage: "checkmark.circle") {
                                    perform { try engine.markNotificationsRead(session.id) }
                                }.disabled(session.unreadNoticeCount == 0)
                                    .help("알림 배지를 지웁니다. 답변이 필요한 질문은 그대로 남습니다.")
                                if manualLayout, let index = displayed.firstIndex(where: { $0.id == session.id }) {
                                    Divider()
                                    Button("위로 이동", systemImage: "arrow.up") {
                                        perform { try engine.moveSessions(fromOffsets: IndexSet(integer: index), toOffset: index - 1, visibleIDs: displayed.map(\.id)) }
                                    }.disabled(index == 0)
                                        .help(index == 0 ? "현재 목록의 첫 번째 세션입니다." : "이 세션을 한 칸 위로 이동하고 순서를 저장합니다.")
                                    Button("아래로 이동", systemImage: "arrow.down") {
                                        perform { try engine.moveSessions(fromOffsets: IndexSet(integer: index), toOffset: index + 2, visibleIDs: displayed.map(\.id)) }
                                    }.disabled(index == displayed.count - 1)
                                        .help(index == displayed.count - 1 ? "현재 목록의 마지막 세션입니다." : "이 세션을 한 칸 아래로 이동하고 순서를 저장합니다.")
                                }
                            }
                        } primaryAction: { ids in
                            let flatIDs: [String?]
                            if !groups.isEmpty {
                                flatIDs = []
                            } else if groupByClient {
                                flatIDs = clientSections(rows, client: \.agent).flatMap { [nil] + $0.rows.map { Optional($0.id) } }
                            } else {
                                flatIDs = rows.map { $0.id }
                            }
                            if let session = primaryActionSession(ids, rowIDs: flatIDs) { reveal(session) }
                        }
                    }
                    Divider()
                    HStack {
                        Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                            .help("이 Mac의 Terminal·VS Code에서 실행 중인 Claude Code·Codex만 표시합니다.")
                        Text("이 Mac의 터미널").foregroundStyle(.secondary)
                        Spacer()
                        Text(manualLayout ? "드래그로 순서 변경" : sortDescription).foregroundStyle(.secondary)
                            .help(manualLayout ? "행을 위아래로 드래그하면 순서를 저장합니다. 앱을 다시 열어도 유지됩니다. 검색·필터에서는 보이는 항목끼리만 이동합니다. 우클릭으로 위·아래 이동도 할 수 있습니다." : "상단 정렬 메뉴에서 기준과 방향을 변경합니다.")
                        if !manualLayout {
                            Button("정렬 해제", action: clearSort)
                                .buttonStyle(.borderless)
                                .help("기존 그룹과 드래그 순서로 돌아갑니다.")
                        }
                    }.font(.caption).padding(12)
                }.frame(minWidth: 300, idealWidth: 380, maxWidth: 500)
                detail.frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
    private func restartableIDs(_ sessions: [AgentSession]) -> [String] {
        let active = engine.snapshot.sessionRestart?.items.filter { !$0.phase.isFinished } ?? []
        let running = Set(active.flatMap { [$0.id, $0.newSessionID].compactMap { $0 } })
        return sessions.filter { $0.agent != .shell && $0.phase != .ended && !running.contains($0.id) }.map(\.id)
    }
    private func requestMCPRecovery(_ ids: [String], restart: Bool = false) {
        guard !ids.isEmpty else { return }
        restartForMCP = restart
        confirmingMCP = ids
    }

    private var mcpRecoveryMessage: String {
        let chosen = engine.snapshot.sessions.filter { confirmingMCP?.contains($0.id) == true }
        let direct = restartForMCP ? 0 : chosen.filter { $0.agent == .claude && ![.terminal, .iterm, .pty].contains($0.terminal) }.count
        var parts: [String] = []
        if direct > 0 { parts.append("Claude Code 세션 " + String(direct) + "개에서 /mcp reconnect autoapprove를 실행합니다.") }
        if chosen.count > direct { parts.append("세션 " + String(chosen.count - direct) + "개는 지원되는 터미널에서 Esc로 작업 중단을 요청한 뒤 같은 탭에서 같은 대화를 다시 엽니다. 진행 중인 작업이 중단되고 작성 중인 입력이 사라질 수 있습니다.") }
        return parts.joined(separator: "\n")
    }

    private var selectedRestartIDs: [String] {
        restartableIDs(engine.snapshot.sessions.filter { selection.contains($0.id) })
    }
    private var restartTitle: String { (confirmingRestart?.count ?? 0) == 1 ? "이 세션을 다시 시작할까요?" : "세션 \(confirmingRestart?.count ?? 0)개를 다시 시작할까요?" }
    private var restartMessage: String {
        let chosen = engine.snapshot.sessions.filter { confirmingRestart?.contains($0.id) == true }
        let supported: Set<TerminalKind> = [.terminal, .iterm, .pty]
        let now = chosen.filter { supported.contains($0.terminal) && $0.phase == .idle }.count
        let later = chosen.filter { supported.contains($0.terminal) && $0.phase != .idle }.count
        let unsupported = chosen.count - now - later
        var lines = ["원래 터미널에 Esc로 중단을 요청한 뒤 CLI를 종료하고, 셸이 돌아오면 같은 대화 ID와 원래 실행 옵션으로 다시 엽니다. 자동 승인 설정은 새 세션으로 옮깁니다. '작업 이어가기'를 고르면 다시 열린 세션에 진행하던 작업을 이어가라고 입력합니다."]
        if now > 0 { lines.append("지금 다시 시작: \(now)개") }
        if later > 0 { lines.append("현재 작업을 중단하고 다시 시작: \(later)개. 제출하지 않은 입력은 사라질 수 있습니다.") }
        if unsupported > 0 { lines.append("지원하지 않는 터미널이라 건너뜀: \(unsupported)개 (tmux, Orca, VS Code)") }
        return lines.joined(separator: "\n")
    }
    @ViewBuilder private func restartBanner(_ progress: SessionRestartProgress) -> some View {
        let operations = progress.isActive ? progress.items.filter { !$0.phase.isFinished } : progress.items
        let title = operations.allSatisfy(\.isMCPRecovery) ? "MCP 연결 복구" :
            operations.contains(where: \.isMCPRecovery) ? "세션 작업" : "세션 다시 시작"
        let retryMCP = restartableIDs(engine.snapshot.sessions.filter { session in
            progress.items.contains { $0.isMCPRecovery && $0.phase == .failed && ($0.newSessionID ?? $0.id) == session.id }
        })
        let done = progress.count(.done), failed = progress.count(.failed), cancelled = progress.count(.cancelled)
        let waiting = progress.count(.waiting), working = progress.items.count - done - failed - cancelled - waiting
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if progress.isActive { ProgressView().controlSize(.small) } else {
                    Image(systemName: failed > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill").foregroundStyle(failed > 0 ? .orange : .green)
                }
                Text(title + (progress.isActive ? " 중" : failed > 0 ? " 결과" : " 완료")).font(.callout.weight(.semibold))
                Text(["완료 \(done)", working > 0 ? "진행 \(working)" : nil, waiting > 0 ? "재시작 준비 \(waiting)" : nil,
                      failed > 0 ? "실패 \(failed)" : nil, cancelled > 0 ? "취소 \(cancelled)" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(showingRestartDetails ? "접기" : "자세히") { showingRestartDetails.toggle() }.buttonStyle(.borderless)
                if waiting > 0 { Button("대기 취소") { engine.cancelSessionRestarts() }.help("아직 종료하지 않은 세션의 다시 시작을 취소합니다.") }
                if !retryMCP.isEmpty { Button("재시작으로 복구…") { requestMCPRecovery(retryMCP, restart: true) } }
                if progress.items.contains(where: { $0.phase == .failed && !$0.isMCPRecovery }) { Button("실패한 세션 다시 시도") { engine.retryFailedSessionRestarts() }.help("실패한 세션 가운데 원래 CLI가 아직 실행 중인 세션만 다시 시작합니다. 이미 다시 시작한 세션은 건드리지 않습니다.") }
                if !progress.isActive { Button("닫기") { engine.dismissSessionRestarts(); showingRestartDetails = false } }
            }
            if showingRestartDetails {
                ForEach(progress.items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: item.phase == .done ? "checkmark.circle" : item.phase == .failed ? "exclamationmark.triangle"
                              : item.phase == .cancelled ? "xmark.circle" : "clock").foregroundStyle(item.phase == .failed ? .orange : .secondary)
                        Text(item.title).font(.caption.weight(.medium)).lineLimit(1).frame(maxWidth: 200, alignment: .leading)
                        Text(item.message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }
        }.padding(.horizontal, 20).padding(.vertical, 10).background((failed > 0 ? Color.orange : Color.accentColor).opacity(0.08))
    }
    private var collapsed: Set<String> { Set(collapsedRows.split(separator: "\n").map(String.init)) }
    private func expansion(_ key: String) -> Binding<Bool> {
        Binding(get: { !collapsed.contains(key) }, set: { open in
            var next = collapsed
            if open { next.remove(key) } else { next.insert(key) }
            collapsedRows = next.sorted().joined(separator: "\n")
        })
    }
    private func sessionRow(_ session: AgentSession, grouped: Bool) -> some View {
        SessionRow(session: session, modelLabel: viewUpdates.compactModelLabel(session), position: viewUpdates.position(session), paused: engine.snapshot.paused, selected: selection.contains(session.id),
            setAutomatic: { enabled in setAutomatic(session, enabled: enabled) },
            reveal: { reveal(session) })
            .tag(session.id)
            .padding(.vertical, 2)
            .help((!manualLayout ? "" : grouped ? (session.sessionGroup?.role == .leader ? "그룹장은 그룹의 첫 행에 표시됩니다.\n" : "같은 단계의 세션 사이로 드래그해 순서를 바꿉니다.\n") : "드래그하면 목록 순서를 바꿉니다.\n")
                + (session.canReveal ? "더블클릭하면 이 터미널을 열고 강조합니다." : AppHelp.reveal(session, opening: false))
                + (session.canRenameTerminalTab ? "\n우클릭 메뉴에서 탭 제목을 변경할 수 있습니다." : ""))
    }
    private var sortDescription: String {
        let order = sort == .manual ? sort.title : sort.title + (ascending ? " ↑" : " ↓")
        return groupByClient ? "클라이언트별 · " + order : order
    }

    private func clearSort() {
        sort = .manual
        ascending = true
        groupByClient = false
    }

    private var sortMenu: some View {
        Menu {
            Picker("정렬 기준", selection: $sort) {
                ForEach(SessionListSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.inline)
            Divider()
            Picker("정렬 방향", selection: $ascending) {
                Text("오름차순").tag(true)
                Text("내림차순").tag(false)
            }.pickerStyle(.inline).disabled(sort == .manual)
            Divider()
            Toggle("같은 클라이언트로 묶기", isOn: $groupByClient)
            Divider()
            Button("정렬 해제", action: clearSort).disabled(manualLayout)
        } label: {
            Label("정렬", systemImage: "arrow.up.arrow.down")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("세션 정렬").accessibilityValue(sortDescription)
        .help("세션 정렬 기준과 방향, 클라이언트별 묶음을 선택합니다.")
    }

    private func clientSections<Item>(_ rows: [Item], client: (Item) -> AgentKind) -> [(client: AgentKind, rows: [Item])] {
        let grouped = Dictionary(grouping: rows, by: client)
        return grouped.sorted {
            let order = $0.key.title.localizedStandardCompare($1.key.title)
            return sort == .client && !ascending ? order == .orderedDescending : order == .orderedAscending
        }.map { ($0.key, $0.value) }
    }

    private func clientRows<Item: Identifiable, Content: View>(_ rows: [Item], client: (Item) -> AgentKind,
                                                               @ViewBuilder row: @escaping (Item) -> Content) -> some View {
        ForEach(clientSections(rows, client: client), id: \.client) { section in
            Text(section.client.title)
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader).selectionDisabled()
            ForEach(section.rows, content: row)
        }
    }

    @ViewBuilder private func ungroupedRows(_ displayed: [AgentSession]) -> some View {
        if groupByClient {
            clientRows(displayed, client: \.agent) { session in sessionRow(session, grouped: false) }
        } else {
            ForEach(displayed) { session in sessionRow(session, grouped: false) }
                .onMove(perform: manualLayout ? { offsets, destination in
                    perform { try engine.moveSessions(fromOffsets: offsets, toOffset: destination, visibleIDs: displayed.map(\.id)) }
                } : nil)
        }
    }
    private func orderedGroupIDs() -> [String] {
        var seen = Set<String>()
        let saved = savedGroupOrder.split(separator: "\n").map(String.init).filter { seen.insert($0).inserted }
        var result = saved
        for session in engine.snapshot.sessions {
            if let badge = session.sessionGroup {
                let id = "group:" + badge.groupID.uuidString
                if seen.insert(id).inserted { result.append(id) }
            }
        }
        return result
    }

    private func moveGroups(_ visibleIDs: [String], from offsets: IndexSet, to destination: Int) {
        let current = orderedGroupIDs()
        let visibleSet = Set(visibleIDs)
        guard current.filter(visibleSet.contains) == visibleIDs,
              offsets.allSatisfy(visibleIDs.indices.contains), (0...visibleIDs.count).contains(destination) else { return }
        var moved = visibleIDs
        moved.move(fromOffsets: offsets, toOffset: destination)
        guard moved != visibleIDs else { return }
        var iterator = moved.makeIterator()
        savedGroupOrder = current.map { visibleSet.contains($0) ? iterator.next()! : $0 }.joined(separator: "\n")
    }

    private func treeRows(_ nodes: [SessionListTree.Node]) -> AnyView {
        let movable = nodes.filter { $0.session.sessionGroup?.role != .leader }
        return AnyView(Group {
            ForEach(nodes.filter { $0.session.sessionGroup?.role == .leader }) { node in treeRow(node) }
            if groupByClient {
                clientRows(movable, client: { $0.session.agent }) { node in treeRow(node) }
            } else {
                ForEach(movable) { node in treeRow(node) }
                    .onMove(perform: manualLayout ? { offsets, destination in
                        perform { try moveSiblings(movable, from: offsets, to: destination) }
                    } : nil)
            }
        })
    }

    private func moveSiblings(_ nodes: [SessionListTree.Node], from offsets: IndexSet, to destination: Int) throws {
        guard let first = offsets.first, offsets.allSatisfy(nodes.indices.contains),
              (0...nodes.count).contains(destination), let source = nodes[first].session.sessionGroup else { return }
        // A search can promote children of different hidden parents to the same visible level.
        let siblingIndices = nodes.indices.filter { index in
            let badge = nodes[index].session.sessionGroup
            return badge?.groupID == source.groupID && badge?.parentMemberID == source.parentMemberID
        }
        let neighbor = destination > first ? destination - 1 : destination
        let siblings = IndexSet(siblingIndices)
        guard offsets.isSubset(of: siblings), siblings.contains(neighbor) else {
            throw AppError.message("같은 상위 구성원 아래의 세션으로 옮겨주세요.")
        }
        let ids = siblingIndices.map { nodes[$0].id }
        let moved = IndexSet(siblingIndices.indices.filter { offsets.contains(siblingIndices[$0]) })
        try engine.moveSessions(fromOffsets: moved, toOffset: siblingIndices.prefix { $0 < destination }.count, visibleIDs: ids)
    }

    @ViewBuilder private func treeRow(_ node: SessionListTree.Node) -> some View {
        if node.children.isEmpty {
            sessionRow(node.session, grouped: true)
        } else {
            DisclosureGroup(isExpanded: expansion(node.key)) { treeRows(node.children) } label: {
                sessionRow(node.session, grouped: true)
            }
        }
    }
    private var windowContent: some View {
        content.frame(minWidth: 780, minHeight: 560)
        .windowUpdates(viewUpdates, sources: [
            engine.presentationUpdates.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            engine.$codexAccountTransitionStates.windowChanges,
            engine.$codexHoldRevision.windowChanges,
            engine.$initialDiscoveryComplete.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            notifications.objectWillChange.eraseToAnyPublisher()
        ])
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { openWindow(id: "accounts") } label: { Label("계정·로그인", systemImage: "person.crop.circle") }
                    .labelStyle(.iconOnly).accessibilityIdentifier("account-login-entry")
                    .help("이 Mac의 Codex 계정·로그인과 세션 재연결을 엽니다. ⌘⇧L")
                Button { openWindow(id: "help") } label: { Label("도움말", systemImage: "questionmark.circle") }
                    .help(AppHelp.guide)
                Button { openWindow(id: "history") } label: { Label("승인 내역", systemImage: "clock.arrow.circlepath") }
                    .help(AppHelp.history)
                Button { openWindow(id: "settings") } label: { Label("연결 설정", systemImage: "link") }
                    .help(AppHelp.connections)
                Button {openWindow(id:"profiles")} label: {Label("세션 프로필",systemImage:"rectangle.stack")}
                    .help("창별 대화를 이름 있는 여러 프로필 파일로 저장하고 재부팅 후 복원합니다.")
                Button {openWindow(id:"session-groups")} label: {Label("세션 그룹",systemImage:"person.2")}
                    .help("Codex와 Claude Code 세션을 그룹으로 묶고 구성원을 관리합니다.")
                Menu {
                    Button("선택한 세션 복구…") { requestMCPRecovery(selectedRestartIDs) }.disabled(selectedRestartIDs.isEmpty)
                    Button("전체 세션 복구…") { requestMCPRecovery(restartableIDs(engine.snapshot.sessions)) }
                } label: { Label("MCP 연결 복구", systemImage: "network").accessibilityLabel("MCP 연결 복구") }
                    .accessibilityLabel("MCP 연결 복구")
                    .disabled(restartableIDs(engine.snapshot.sessions).isEmpty)
                    .help("선택한 세션 또는 이 Mac의 전체 세션에서 AutoApprove MCP 연결을 복구합니다.")
                Button { confirmingRestart = selectedRestartIDs } label: {
                    Label("세션 다시 시작", systemImage: "arrow.triangle.2.circlepath")
                }.disabled(selectedRestartIDs.isEmpty)
                    .help("선택한 세션만 원래 터미널에서 같은 대화로 다시 엽니다.")
                Button {
                    do { allAutomationResetMessage = try engine.resetAllAutomation().message }
                    catch { self.error = error.localizedDescription }
                } label: { Label("전체 초기화", systemImage: "arrow.counterclockwise") }
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("모든 세션의 자동화 초기화·재실행")
                    .help("이 Mac의 모든 세션에 쌓인 자동화 대기와 감지 상태를 비우고 다시 감지합니다. 원본 터미널·초안·자동 승인 설정은 유지합니다.")
                Button {
                    refreshing = true
                    let ids = selection
                    Task {
                        await engine.refresh(sessionIDs: ids)
                        await viewUpdates.refreshModels(engine)
                        refreshing = false
                    }
                } label: { Label("새로고침", systemImage: "arrow.clockwise") }
                .disabled(refreshing || selection.isEmpty).keyboardShortcut("r").help(refreshing ? "세션과 연결 상태를 확인하고 있습니다." : "선택한 세션의 화면과 질문 상태를 다시 확인합니다. ⌘R")
                Button { perform { try engine.setPaused(!engine.snapshot.paused) } } label: {
                    Label(engine.snapshot.paused ? "재개" : "일시정지", systemImage: engine.snapshot.paused ? "play.fill" : "pause.fill")
                }.help(AppHelp.pause(engine.snapshot.paused))
            }
        }
        .confirmationDialog("AutoApprove MCP 연결 복구 · 세션 " + String(confirmingMCP?.count ?? 0) + "개", isPresented: Binding(get: { confirmingMCP != nil }, set: { if !$0 { confirmingMCP = nil } }), titleVisibility: .visible) {
            Button(restartForMCP ? "같은 대화로 다시 시작하고 복구" : "복구 시작") {
                if let ids = confirmingMCP { engine.recoverMCPConnections(ids, restartCLI: restartForMCP); showingRestartDetails = true }
                confirmingMCP = nil
            }
            Button("취소", role: .cancel) { confirmingMCP = nil }
        } message: { Text(mcpRecoveryMessage) }
        .confirmationDialog(restartTitle, isPresented: Binding(get: { confirmingRestart != nil }, set: { if !$0 { confirmingRestart = nil } }),
                            titleVisibility: .visible) {
            Button("다시 시작하고 작업 이어가기") { if let ids = confirmingRestart { engine.restartSessions(ids) }; confirmingRestart = nil }
            Button("다시 시작만 하기") { if let ids = confirmingRestart { engine.restartSessions(ids, resume: false) }; confirmingRestart = nil }
            Button("취소", role: .cancel) { confirmingRestart = nil }
        } message: { Text(restartMessage) }
        .alert("요청을 처리하지 못했습니다", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("확인") { error = nil }
                .help("오류 안내를 닫고 세션 목록으로 돌아갑니다.")
        } message: { Text(error ?? "") }
        .sheet(item: $editingSession) { session in
            SessionCustomizationEditor(session: session,
                isAvailable: engine.snapshot.sessions.contains { $0.id == session.id && $0.phase != .ended },
                save: { try engine.setCustomization(session.id, value: $0) })
        }
        .sheet(item: $renamingTab) { session in
            SessionTabTitleEditor(session: session, previousTitle: previousTabTitles[session.id],
                isAvailable: engine.snapshot.sessions.contains { $0.id == session.id && $0.canRenameTerminalTab }) { title in
                    try await engine.renameTerminalTab(session, title: title)
                    previousTabTitles[session.id] = try? TerminalTabLabel(title: session.editableTabTitle).validated().title
                }
        }
    }
    private var monitoredWindow: some View {
        let targets = viewUpdates.isVisible ? Set(engine.snapshot.sessions.compactMap(WindowViewUpdates.PositionTarget.init)) : []
        return windowContent
        .task(id: targets) { await viewUpdates.observePositions(targets) }
        .task(id: viewUpdates.isVisible ? engine.snapshot.sessions.filter { $0.agent != .shell && $0.phase != .ended }
            .map { $0.id + "/" + ($0.codexApprovalBinding?.threadID ?? $0.providerID ?? "") }.sorted() : []) {
            if viewUpdates.isVisible { await viewUpdates.observeModels(engine) }
        }
        .onChange(of: visible.map(\.id)) { _, ids in
            selection.formIntersection(ids)
            if selection.isEmpty, let first = ids.first { selection = [first] }
            if !previousTabTitles.isEmpty {
                let live = Set(engine.snapshot.sessions.filter(\.canRenameTerminalTab).map(\.id))
                previousTabTitles = previousTabTitles.filter { live.contains($0.key) }
            }
        }
    }

    var body: some View {
        monitoredWindow
        .onAppear { showing = true; questionDrafts.retain(liveQuestionIDs); readVisibleNotifications() }
        .onDisappear { showing = false }
        .onChange(of: viewUpdates.isVisible) { _, visible in if visible { readVisibleNotifications() } }
        .onChange(of: selection) { _, _ in readVisibleNotifications() }
        .onChange(of: liveQuestionIDs) { _, keys in questionDrafts.retain(keys) }
        .onChange(of: selectedUnreadIDs) { _, _ in readVisibleNotifications() }
        .onChange(of: selectedNotificationKeys) { _, _ in readVisibleNotifications() }
        .onChange(of: editingSession?.id ?? renamingTab?.id) { _, id in if id == nil { readVisibleNotifications() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in readVisibleNotifications() }
    }
    @ViewBuilder private var detail: some View {
        if selection.count > 1 {
            let canEnable = engine.snapshot.sessions.contains { selection.contains($0.id) && $0.canEnableAutomatic }
            let canDisable = engine.snapshot.sessions.contains { selection.contains($0.id) && $0.automatic }
            VStack(alignment: .leading, spacing: 16) {
                Text("\(selection.count)개 세션 선택됨").font(.title2.weight(.semibold))
                SessionBatchSettingsButton(engine: engine, sessions: engine.snapshot.sessions.filter { selection.contains($0.id) }, modelUpdates: viewUpdates)
                HStack {
                    Button("자동 승인 켜기") {
                        for session in engine.snapshot.sessions where selection.contains(session.id) && session.canEnableAutomatic {
                            setAutomatic(session, enabled: true)
                        }
                    }
                        .disabled(!canEnable)
                        .help(canEnable ? "선택한 연결 세션의 자동 승인을 켭니다.\n" + AppHelp.automaticDescription : "선택한 세션 중 연결된 세션이 없습니다. 연결 설정을 먼저 확인하세요.")
                    Button("자동 승인 끄기") { for id in selection { perform { try engine.setAutomatic(id, enabled: false) } } }
                        .disabled(!canDisable)
                        .help(canDisable ? "선택한 모든 세션의 자동 승인을 끕니다. 진행 중인 작업은 계속됩니다." : "선택한 세션의 자동 승인이 모두 꺼져 있습니다.")
                }
                Spacer()
            }.padding(24)
        } else if let id = selection.first, let session = engine.snapshot.sessions.first(where: { $0.id == id }) {
            VStack(spacing:0) {
            SessionDetail(session: session, events: engine.snapshot.events.filter { event in event.sessionID == id || session.backgroundChildren.contains(where: { $0.id == event.sessionID }) }, paused: engine.snapshot.paused, openingTerminal: openingTerminal,
                          setAutomatic: { enabled in setAutomatic(session, enabled: enabled) },
                          resetAutomation: { try engine.resetAutomation(id) },
                          reveal: { reveal(session) }, edit: { editingSession = session }, connect: { openWindow(id: "settings") }, showHistory: { openWindow(id: "history") },
                          dismissQuestion: { questionID in perform { try engine.dismissQuestion(sessionID: id, questionID: questionID) } },
                          replyQuestion: { questionID, answer in try await engine.replyToQuestion(sessionID: id, questionID: questionID, answer: answer) },
                          beginReply: { questionID in perform { try engine.beginQuestionReply(sessionID: id, questionID: questionID) } },
                          cancelAutomaticReply: { questionID in perform { try engine.cancelQuestionAutomaticReply(sessionID: id, questionID: questionID) } },
                          cancelCapacityResume: { engine.cancelCapacityResume(id) },
                          approveClaude: { sourceID, requestID, automatic in try engine.answerClaudeApproval(sessionID: sourceID, requestID: requestID, enableAutomatic: automatic) },
                          releaseClaude: { sourceID, requestID in try engine.releaseClaudeApproval(sessionID: sourceID, requestID: requestID) },
                          questionDrafts: questionDrafts,
                          approvalEngine:engine,
                          modelLabel: viewUpdates.modelLabel(session),
                          modelUpdates: viewUpdates,
                          checkCodexProgress:{try engine.requestCodexProgressCheck(id)},cancelCodexProgress:{engine.cancelCodexProgressCheck(id)},
                          osPermissionStatus:engine.snapshot.osPermissions,
                          setOSPermissionAllowed:{try engine.setOSPermissionPolicy(id,allowed:$0)},
                          assignOSPermission:{try engine.assignOSPermission(id,requestID:$0,token:$1,remember:$2)},
                          removeOSPermissionTarget:{try engine.removeOSPermissionTarget(id,targetID:$0)},
                          acknowledgeOSPermission:{try engine.acknowledgeOSPermission(id,requestID:$0,token:$1)})
                .id(session.id)
            }
        } else {
            ContentUnavailableView { Label("터미널 작업을 한곳에서", systemImage: "terminal").help("목록에서 세션을 선택하면 요청과 승인 내역을 볼 수 있습니다.") } description: {
                Text("세션을 선택해 상태를 확인하고 자동 승인을 켜세요.\n처음 사용하는 경우 연결 설정부터 시작하세요.")
            } actions: { Button("연결 설정 열기") { openWindow(id: "settings") }.help(AppHelp.connections) }
        }
    }
    private func singleSession(_ ids: Set<String>) -> AgentSession? {
        guard ids.count == 1, let id = ids.first else { return nil }
        return engine.snapshot.sessions.first { $0.id == id }
    }
    private func primaryActionSession(_ ids: Set<String>, rowIDs: [String?]) -> AgentSession? {
        // SwiftUI passes the entire selection on a double-click. Resolve the row
        // under that mouse event so a multi-selection opens only the clicked tab.
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown,
           let content = event.window?.contentView {
            func clickedRow(in view: NSView) -> Int? {
                if let table = view as? NSTableView, table.numberOfRows == rowIDs.count {
                    let point = table.convert(event.locationInWindow, from: nil)
                    let row = table.row(at: point)
                    if table.visibleRect.contains(point), rowIDs.indices.contains(row) { return row }
                }
                for child in view.subviews { if let row = clickedRow(in: child) { return row } }
                return nil
            }
            if let row = clickedRow(in: content), let id = rowIDs[row], ids.contains(id) { return singleSession([id]) }
        }
        return singleSession(ids)
    }
    private func setAutomatic(_ session: AgentSession, enabled: Bool) {
        if enabled && session.canReconnectCodexApprovals {
            Task { @MainActor in
                do { try await engine.requestAutomatic(session.id, enabled: true) }
                catch is CancellationError {}
                catch { self.error = error.localizedDescription }
            }
        } else {
            perform { try engine.setAutomatic(session.id, enabled: enabled) }
        }
    }
    private func perform(_ operation: () throws -> Void) { do { try operation() } catch { self.error = error.localizedDescription } }
    private func readVisibleNotifications() {
        Task { @MainActor in
            await Task.yield()
            guard showing, viewUpdates.isVisible, editingSession == nil, renamingTab == nil, error == nil, NSApp.isActive,
                  NSApp.keyWindow?.identifier?.rawValue == "main", selection.count == 1,
                  let id = selection.first else { return }
            perform { try engine.markNotificationsRead(id) }
        }
    }
    private func reveal(_ session: AgentSession) {
        guard !openingTerminal else { return }
        guard session.canReveal else { error = AppHelp.reveal(session, opening: false); return }
        openingTerminal = true
        Task {
            defer { openingTerminal = false }
            do {
                try await openTerminal(session, engine)
                try engine.markNotificationsRead(session.id)
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct SessionRow: View {
    let session: AgentSession
    let modelLabel: String
    var position: TerminalListPosition? = nil
    let paused: Bool
    let selected: Bool
    let setAutomatic: (Bool) -> Void
    let reveal: () -> Void
    @StateObject private var actions = SessionRowActions()

    var body: some View {
        // Update the live handlers even when the display value is unchanged.
        // The box belongs to this row, not to the parent captured by a handler.
        let _ = actions.update(automatic: setAutomatic, reveal: reveal)
        SessionRowDisplay(session: session, modelLabel: modelLabel, position: position, paused: paused, selected: selected, actions: actions).equatable()
    }
}

@MainActor
private final class SessionRowActions: ObservableObject, Equatable {
    private var automaticHandler: ((Bool) -> Void)?
    private var revealHandler: (() -> Void)?

    func update(automatic: @escaping (Bool) -> Void, reveal: @escaping () -> Void) {
        automaticHandler = automatic; revealHandler = reveal
    }
    func setAutomatic(_ value: Bool) { automaticHandler?(value) }
    func reveal() { revealHandler?() }
    nonisolated static func == (lhs: SessionRowActions, rhs: SessionRowActions) -> Bool { lhs === rhs }
}

/// Display equality never freezes the handlers above. Only timestamps that no
/// row label, control or help text reads are removed from the display value.
private struct SessionRowDisplay: View, Equatable {
    let session: AgentSession
    let modelLabel: String
    var position: TerminalListPosition? = nil
    let paused: Bool
    let selected: Bool
    let actions: SessionRowActions

    init(session: AgentSession, modelLabel: String, position: TerminalListPosition? = nil, paused: Bool, selected: Bool, actions: SessionRowActions) {
        self.modelLabel = modelLabel
        self.position = position
        var display = session
        display.lastActivity = .distantPast
        display.codexQuestionsObservedAt = nil
        self.session = display; self.paused = paused; self.selected = selected; self.actions = actions
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(session.project).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .help(session.cwd + "\n" + session.displayedTerminalTitle)
                Spacer(minLength: 2)
                if session.phase != .ended, [.terminal, .iterm].contains(session.terminal) {
                    Text(position.map { "창 \($0.window) · 탭 \($0.tab)" } ?? "창·탭 —")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                        .help(position == nil ? "현재 창·탭 위치를 확인할 수 없습니다." : "\(session.terminal.title)의 현재 창 번호와 탭 순서")
                }
                PhaseLabel(session: session, highlighted: selected).font(.caption2).lineLimit(1)
                if session.agent != .shell {
                    Toggle("자동 승인", isOn: Binding(get: { session.automatic }, set: actions.setAutomatic))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                        .disabled(!session.canEnableAutomatic && !session.automatic).help(AppHelp.automatic(session, paused: paused))
                }
            }
            HStack(spacing: 5) {
                Text(session.agent.title).fixedSize().help(modelLabel)
                if session.agent != .shell {
                    let fields = modelLabel.components(separatedBy: " · ")
                    Text(fields.first ?? modelLabel).lineLimit(1).truncationMode(.middle).help(modelLabel)
                    if fields.count > 1 {
                        Text(fields.dropFirst().joined(separator: " · ")).lineLimit(1).layoutPriority(1).help(modelLabel)
                    }
                }
                if session.canRenameTerminalTab, let title = session.terminalTitle, !title.isEmpty {
                    Spacer(minLength: 1)
                    Text(title).lineLimit(1).truncationMode(.tail)
                        .accessibilityLabel("터미널 탭 제목")
                        .accessibilityValue(title)
                        .help(title + "\n우클릭 메뉴에서 탭 제목을 변경할 수 있습니다.")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: Text("터미널 열기")) { actions.reveal() }
    }
}

/// The collapsible row of one session group. A collapsed group still shows members that need attention.
private struct SessionGroupHeader: View {
    let group: SessionListTree.Group
    let expanded: Bool
    var body: some View {
        HStack(spacing: 8) {
            Label(group.name, systemImage: group.hasLeader ? "person.3.sequence" : "person.2")
                .font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            Text("\(group.sessionCount)개").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if group.attentionCount > 0 {
                Label("확인 필요 \(group.attentionCount)", systemImage: "hand.raised").font(.caption.weight(.medium)).foregroundStyle(.orange).fixedSize()
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .accessibilityHint(expanded ? "접으면 구성원 행을 숨깁니다." : "펼치면 구성원 행을 보여 줍니다.")
            .help((group.hasLeader ? "그룹장 아래에 지시를 받는 구성원을 들여 써서 보여 줍니다." : "그룹장이 없는 그룹입니다.")
                + " 접어도 확인이 필요한 구성원 수는 계속 보입니다.")
    }
}

/// Tells the group leader apart from the members it directs, and shows a member's group task.
struct SessionGroupBadgeLabel: View {
    let badge: SessionGroupBadge
    var selected = false
    private var title: String {
        var text: String
        switch badge.role {
        case .leader: text = "그룹장 · \(badge.groupName)" + (badge.childCount > 0 ? " · 하위 \(badge.childCount)개" : "")
        case .member: text = "\(badge.groupName) · 지시: \(badge.parentTitle ?? "그룹장")"
        case .unranked: text = badge.groupName
        }
        if badge.otherGroupCount > 0 { text += " 외 \(badge.otherGroupCount)개 그룹" }
        return text
    }
    private var symbol: String {
        switch badge.role { case .leader: "crown.fill"; case .member: "arrow.turn.down.right"; case .unranked: "person.2" }
    }
    private var task: (title: String, symbol: String, attention: Bool)? {
        switch badge.task {
        case .working: ("그룹 작업 중", "hourglass", false)
        case .question: ("질문 대기", "questionmark.bubble", true)
        case .approval: ("승인 대기", "hand.raised", true)
        case .reporting: ("보고 전달 대기", "paperplane", false)
        case nil: nil
        }
    }
    private var help: String {
        var lines: [String]
        switch badge.role {
        case .leader: lines = ["‘\(badge.groupName)’ 그룹의 그룹장입니다. 직속 구성원 \(badge.childCount)개에게 작업을 지시합니다."]
        case .member: lines = ["‘\(badge.groupName)’ 그룹의 구성원입니다. ‘\(badge.parentTitle ?? "그룹장")’ 세션이 작업을 지시합니다."]
        case .unranked: lines = ["‘\(badge.groupName)’ 그룹의 구성원입니다. 이 그룹에는 그룹장이 없습니다."]
        }
        if let task {
            lines.append(task.title + (badge.task == .question ? ": 지시한 세션이 선택지를 골라 답해야 합니다."
                : badge.task == .approval ? ": 사용자가 위임한 승인입니다. 지시한 세션이 선택하면 사용자 승인으로 처리합니다." : ""))
        }
        if badge.pendingReports > 0 { lines.append("하위 구성원의 보고와 질문 \(badge.pendingReports)건이 이 세션의 터미널 입력을 기다립니다.") }
        if badge.otherGroupCount > 0 { lines.append("다른 그룹 \(badge.otherGroupCount)개에도 속해 있습니다. 세션 그룹 창에서 확인하세요.") }
        return lines.joined(separator: "\n")
    }
    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(badge.role == .leader ? .semibold : .regular))
                .foregroundStyle(selected ? Color.primary : badge.role == .leader ? Color.orange : Color.secondary)
                .lineLimit(1).truncationMode(.middle)
            if let task {
                Label(task.title, systemImage: task.symbol).font(.caption).fixedSize()
                    .foregroundStyle(selected ? Color.primary : task.attention ? Color.orange : Color.secondary)
            }
            if badge.pendingReports > 0 {
                Label("보고 \(badge.pendingReports)건", systemImage: "tray.and.arrow.down").font(.caption.monospacedDigit()).fixedSize()
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
            }
        }.help(help).accessibilityElement(children: .combine)
    }
}

private struct GitBranchLabel: View {
    let session: AgentSession
    var compact = false
    private var title: String {
        session.gitBranch?.label ?? (session.cwd.isEmpty ? "폴더 확인 중…" : "브랜치 확인 중…")
    }
    var body: some View {
        Label(title, systemImage: "arrow.triangle.branch")
            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            .lineLimit(compact ? 1 : nil).truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: !compact)
            .accessibilityLabel("Git 브랜치: \(title)")
            .help(AppHelp.gitBranch(session))
    }
}

struct PhaseLabel: View {
    let session: AgentSession
    var highlighted = false
    var body: some View {
        Label(session.automaticWaitingForConnection ? (session.codexApprovalConflict == true ? "현재 대화 확인 필요" : "연결 필요 · 자동 승인 대기") : session.phaseTitle, systemImage: symbol).foregroundStyle(highlighted ? Color.primary : color)
            .help(AppHelp.phase(session))
    }
    private var symbol: String {
        if session.automaticWaitingForConnection { return "exclamationmark.triangle" }
        if session.isMonitoring { return "antenna.radiowaves.left.and.right" }
        switch session.phase { case .approval, .input: return "hand.raised"; case .working: return "bolt"; case .idle: return "checkmark.circle"; case .ended: return "stop.circle"; case .unknown: return "circle.dashed" }
    }
    private var color: Color {
        if session.automaticWaitingForConnection { return .orange }
        switch session.phase { case .approval, .input: return .orange; case .working: return .primary; case .idle: return .green; case .ended, .unknown: return .secondary }
    }
}

private struct SessionDetail: View {
    let session: AgentSession
    let events: [AuditEvent]
    let paused: Bool
    let openingTerminal: Bool
    let setAutomatic: (Bool) -> Void
    let resetAutomation: () throws -> AutomationResetResult
    let reveal: () -> Void
    let edit: () -> Void
    let connect: () -> Void
    let showHistory: () -> Void
    let dismissQuestion: (String) -> Void
    let replyQuestion: (String, String) async throws -> Void
    let beginReply: (String) -> Void
    let cancelAutomaticReply: (String) -> Void
    let cancelCapacityResume: () -> Void
    let approveClaude: (String, String, Bool) throws -> Void
    let releaseClaude: (String, String) throws -> Void
    var questionDrafts: QuestionReplyDrafts? = nil
    var approvalEngine: ApprovalEngine? = nil
    var modelLabel: String = ""
    let modelUpdates: WindowViewUpdates
    var checkCodexProgress:(() throws -> Void)?=nil
    var cancelCodexProgress:(() -> Void)?=nil
    var osPermissionStatus:OSPermissionMonitorStatus?=nil
    var setOSPermissionAllowed:(([OSPermissionKind]) throws -> Void)?=nil
    var assignOSPermission:((String,String,Bool) throws -> Void)?=nil
    var removeOSPermissionTarget:((String) throws -> Void)?=nil
    var acknowledgeOSPermission:((String,String) throws -> Void)?=nil
    @State private var noticesExpanded = false
    @State private var historyExpanded = false
    @State private var automationResetMessage: String?
    @State private var automationResetFailed = false
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(session.agent.title).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        Spacer()
                        Button(action: edit) { Label("표시 편집", systemImage: "pencil") }.controlSize(.small)
                            .help("이 세션의 표시 이름, 메모와 식별 색상을 편집합니다.")
                        Button(action: reveal) { Label(openingTerminal ? "여는 중…" : "터미널 열기", systemImage: "arrow.up.forward.app") }.controlSize(.small)
                            .disabled(!session.canReveal || openingTerminal)
                            .help(AppHelp.reveal(session, opening: openingTerminal))
                    }
                    Text(session.project).font(.title.weight(.semibold)).lineLimit(2).textSelection(.enabled)
                        .help(session.cwd.isEmpty ? "프로젝트 경로 미확인" : session.cwd)
                }
                if session.agent != .shell, let approvalEngine {
                    VStack(alignment: .leading, spacing: 4) {
                        SessionBatchSettingsButton(engine: approvalEngine, sessions: [session], modelUpdates: modelUpdates)
                        Text(modelLabel).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if session.agent == .shell {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("일반 터미널").font(.headline)
                        Text("이 터미널에서 Claude Code나 Codex를 실행하면 도구의 상태와 자동 승인 설정이 표시됩니다.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if session.terminal == .vscode && !session.canReveal {
                            Button("VS Code 연결 설정") { connect() }
                                .help(AppHelp.connections)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Toggle("자동 승인", isOn: Binding(get: { session.automatic }, set: setAutomatic))
                                .font(.headline).toggleStyle(.switch).disabled(!session.canEnableAutomatic && !session.automatic)
                                .help(AppHelp.automatic(session, paused: paused))
                            Spacer()
                            Button {
                                do { automationResetMessage = try resetAutomation().message; automationResetFailed = false }
                                catch { automationResetMessage = error.localizedDescription; automationResetFailed = true }
                            } label: { Label("자동화 초기화·재실행", systemImage: "arrow.clockwise") }
                                .disabled(session.phase == .ended)
                                .help("이 세션의 자동 입력 대기와 감지 캐시를 비우고 현재 상태부터 다시 감지합니다. 원본 터미널과 작성 중인 초안은 유지합니다.")
                        }
                        if let automationResetMessage {
                            Text(automationResetMessage).font(.callout)
                                .foregroundStyle(automationResetFailed ? Color.red : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !session.canEnableAutomatic { Button("연결 설정") { connect() }.help(AppHelp.connections) }
                    }
                }
                if session.agent == .codex, let approvalEngine, session.phase != .ended {
                    CodexAutomationHoldView(reason: session.automatic ? approvalEngine.codexApprovalHoldReason(sessionID: session.id) : nil)
                }
                if session.agent == .codex, let approvalEngine {
                    CodexSessionAccountView(engine:approvalEngine,sessionID:session.id)
                        .id(session.id)
                }
                Divider()
                if session.agent != .shell {
                    OSPermissionPolicyView(session:session,status:osPermissionStatus,paused:paused,setAllowed:setOSPermissionAllowed,assign:assignOSPermission,remove:removeOSPermissionTarget,acknowledge:acknowledgeOSPermission)
                    Divider()
                }
                if session.agent == .codex, let approvalEngine, session.phase != .ended {
                    CodexApprovalConnectionView(session:session,engine:approvalEngine)
                    Divider()
                }
                ForEach(([session] + session.backgroundChildren).filter { $0.systemSafety != nil }) { source in
                    if let notice = source.systemSafety {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(notice.risk.title, systemImage: "exclamationmark.shield")
                                .font(.headline).foregroundStyle(.red)
                            Text(notice.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                            if source.id != session.id { Text("백그라운드 실행 · \(source.tty)").font(.caption).foregroundStyle(.secondary) }
                            if notice.phase == .detected && (!session.automatic || paused) {
                                Text(paused ? "전체 일시정지 중입니다. 자동 안내는 재개한 뒤 진행합니다." : "자동 승인을 켜면 이 요청을 거절하고 원본을 보존하는 방법을 안내합니다.")
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            DisclosureGroup("요청과 안전한 대안") {
                                Text(notice.request).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                                Text(notice.risk.guidance).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.red.opacity(0.35), lineWidth: 1))
                        Divider()
                    }
                }
                if ([session] + session.backgroundChildren).contains(where: { $0.pendingSummary != nil && $0.phase != .ended }) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("현재 요청").font(.headline)
                        ForEach(([session] + session.backgroundChildren).filter { $0.pendingSummary != nil && $0.phase != .ended }) { source in
                            VStack(alignment: .leading, spacing: 8) {
                                if source.id != session.id {
                                    Label("백그라운드 작업", systemImage: "terminal")
                                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                        .help("질문을 보낸 실행: \(source.tty) · PID \(source.pid)")
                                }
                                if let approvals = source.claudeApprovals, !approvals.isEmpty {
                                    ForEach(approvals) { approval in
                                        ClaudeApprovalControls(approval: approval, automatic: session.automatic, paused: paused,
                                            canReveal: session.canReveal, openingTerminal: openingTerminal,
                                            approve: { enabled in try approveClaude(source.id, approval.id, enabled) },
                                            release: { try releaseClaude(source.id, approval.id); reveal() })
                                            .id(approval.id)
                                    }
                                } else {
                                    Text(source.pendingSummary ?? "")
                                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                                    Text("이 요청은 터미널에서 답할 수 있습니다.")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Button(action: reveal) { Label(openingTerminal ? "여는 중…" : "터미널에서 답하기", systemImage: "arrow.up.forward.app") }
                                        .disabled(!session.canReveal || openingTerminal).help(AppHelp.reveal(session, opening: openingTerminal))
                                }
                            }
                        }
                    }
                    Divider()
                }
                if session.agent == .codex {
                    CodexQuestionList(session: session, openingTerminal: openingTerminal, dismiss: dismissQuestion,
                        reply: replyQuestion, reveal: reveal, beginReply: beginReply, cancelAutomaticReply: cancelAutomaticReply,
                        drafts: questionDrafts)
                }
                Divider()
                DisclosureGroup("세션 정보") {
                    VStack(alignment: .leading, spacing: 6) {
                        if !session.backgroundChildren.isEmpty {
                            Text("이 터미널의 백그라운드 \(session.backgroundChildren.count)개에도 같은 자동 승인 설정이 적용됩니다.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Label(session.codexApprovalConflict == true ? "현재 대화 확인 필요" :
                              session.codexApprovalMonitoring == true ? "Codex 서버 감시 중" :
                              session.channel == .none && session.canApprove ? "백그라운드 훅 연결됨" : session.channel.title, systemImage: session.canApprove ? "link" : "link.badge.plus")
                            .font(.callout.weight(.medium))
                            .help(AppHelp.approvalSource(session))
                        Text(session.codexApprovalConflict == true || (session.codexApprovalMonitoring == true && session.channel == .none) ?
                             AppHelp.approvalSource(session) : session.detail)
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if let color = session.customization?.color { SessionColorTag(color: color) }
                            Text(session.displayedTerminalTitle)
                                .font(.callout.weight(session.customization?.title.isEmpty == false ? .medium : .regular))
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }.foregroundStyle(.secondary)
                        if session.customization?.title.isEmpty == false {
                            Text("원래 제목: \(session.terminalTitle ?? "터미널 제목 미확인")")
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(session.cwd.isEmpty ? "프로젝트 경로를 확인하지 못했습니다." : session.cwd)
                            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        GitBranchLabel(session: session).textSelection(.enabled)
                        HStack(spacing: 16) { PhaseLabel(session: session); Text("PID \(session.pid)").monospacedDigit().foregroundStyle(.secondary).help(AppHelp.pid); Text(session.terminal.title).foregroundStyle(.secondary) }.font(.callout)
                        if !session.tty.isEmpty {
                            Text(session.tty).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                                .help(AppHelp.tty)
                        }
                        if session.terminal == .claudeBackground {
                            Text("Claude가 만든 백그라운드 가상 터미널입니다. 독립된 Terminal 탭으로 열 수 없으며, 원래 Claude 세션에서 확인할 수 있습니다.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if let note = session.customization?.note, !note.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("메모", systemImage: "note.text").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                Text(note).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }.padding(.top, 8)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    if let since = session.idleSince, session.phase == .idle {
                        HStack(spacing: 5) {
                            Text("대기 감지 후")
                            Text(since, style: .relative).monospacedDigit()
                        }.font(.callout.weight(.medium))
                            .help("앱이 이번 입력 대기를 감지한 뒤의 시간입니다. 앱 재실행 전의 대기 시간은 포함하지 않습니다.")
                    }
                    Text(session.activityDetail ?? "연결 후 작업 상태를 확인할 수 있습니다.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let resume = session.capacityResume {
                        CapacityResumeStatus(resume: resume, cancel: cancelCapacityResume)
                    }
                    if let progress=session.codexProgressRecovery {
                        CodexProgressStatusView(progress:progress,paused:paused,automatic:session.automatic,working:session.phase == .working,check:checkCodexProgress,cancel:cancelCodexProgress).padding(.top,8)
                    }
                    if let error = session.completionError, session.agent != .codex || error != session.codexQuestionsError {
                        Label(error, systemImage: "bell.slash").font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .help("이 세션의 작업 완료를 확인하지 못했습니다. 기록을 다시 읽으면 자동으로 갱신합니다.\n" + error)
                    }
                }
                if let notices = session.notices, !notices.isEmpty {
                    DisclosureGroup("최근 알림 · \(notices.count)개", isExpanded: $noticesExpanded) {
                        if noticesExpanded {
                            ForEach(notices.prefix(5)) { notice in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Label(notice.title, systemImage: notice.kind == .completion ? "checkmark.circle" : "bubble.left")
                                            .font(.callout.weight(.medium))
                                        Spacer(minLength: 4)
                                        Text(notice.date, style: .time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            .help(notice.date.formatted(date: .complete, time: .standard))
                                    }
                                    Text(notice.summary).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                }
                            }
                            Text("이 화면을 열람하면 읽음으로 표시됩니다. 질문에 대한 답변은 별도로 진행해주세요.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                }
                if session.agent != .shell {
                    DisclosureGroup("최근 승인 내역 · \(events.count)건", isExpanded: $historyExpanded) {
                        if historyExpanded {
                            VStack(alignment: .leading, spacing: 6) {
                                Button("전체 내역 보기", action: showHistory).controlSize(.small)
                                    .help(AppHelp.history)
                                if events.isEmpty {
                                    Text("아직 처리한 요청이 없습니다.\n이 세션에서 발생한 승인 내역이 여기에 표시됩니다.").font(.callout).foregroundStyle(.secondary).lineSpacing(4)
                                }
                                ForEach(events.prefix(40)) { event in
                                    ApprovalEventDisclosure(event: event)
                                    if event.id != events.prefix(40).last?.id { Divider() }
                                }
                            }
                        }
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color(nsColor: .textBackgroundColor))
    }
}

private struct ClaudeApprovalControls: View {
    let approval: ClaudeApproval
    let automatic: Bool
    let paused: Bool
    let canReveal: Bool
    let openingTerminal: Bool
    let approve: (Bool) throws -> Void
    let release: () throws -> Void
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let risk = approval.systemCommandRisk {
                Label(risk.title, systemImage: "exclamationmark.shield").font(.callout.weight(.semibold)).foregroundStyle(.red)
                Text("이 명령을 거절하고 같은 대화에 안전한 대안을 전달합니다.").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text(approval.summary).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if approval.sending {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Claude에 응답 전달 중…") }
                    .font(.callout).accessibilityElement(children: .combine)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { approvalButtons }
                    VStack(alignment: .leading, spacing: 8) { approvalButtons }
                }
                if let deadline = approval.automaticAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let seconds = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
                        Text(seconds > 0 ? "\(seconds)초 후 자동 응답: \(approval.answer)" : "자동 응답을 준비하고 있습니다…")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(paused ? "전체 일시정지 중입니다. 이번 요청만 직접 응답할 수 있습니다." : "이번 요청에만 응답합니다. 자동 승인을 켜면 다음 지원 요청도 처리합니다.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Button(action: { perform(release) }) {
                    Label(openingTerminal ? "여는 중…" : "터미널에서 답하기", systemImage: "arrow.up.forward.app")
                }.disabled(!canReveal || openingTerminal)
                    .help("앱의 응답 대기를 끝내고 메인 터미널에서 이 질문에 답합니다.")
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }
    @ViewBuilder private var approvalButtons: some View {
        if approval.systemCommandRisk == nil && approval.questions != nil && approval.answer.isEmpty {
            Text("휴대폰 웹의 ‘질문·메시지’에서 선택지를 고르거나 답변을 입력할 수 있습니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Button(approval.buttonTitle) { perform { try approve(false) } }
                .buttonStyle(.borderedProminent)
                .help(approval.systemCommandRisk != nil ? "이 요청을 거절하고 같은 대화에 원본을 보존하는 방법을 안내합니다." : "이번 요청의 응답: \(approval.answer). 항상 허용 규칙은 추가하지 않습니다.")
            if approval.systemCommandRisk == nil && !automatic && !paused {
                Button("허용하고 자동 승인 켜기") { perform { try approve(true) } }
                    .help("현재 요청에 응답하고 이 메인 세션과 연결된 백그라운드의 자동 승인을 켭니다.")
            }
        }
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil } catch { self.error = error.localizedDescription }
    }
}

struct ApprovalEventDisclosure: View {
    let event: AuditEvent
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup(isExpanded: $expanded) {
                // A collapsed native disclosure still builds its content. Keep
                // long request text out of the layout tree until it is opened.
                if expanded {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(event.source + (event.tool.map { " · " + $0 } ?? ""))
                            .font(.caption).foregroundStyle(.secondary)
                        if let answer = event.answer {
                            Text("전달한 답변: \(answer)").font(.callout.weight(.medium)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("전체 요청").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(event.requestText).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(AppHelp.result(event.result)).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }.padding(.top, 8).padding(.bottom, 4).frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(event.outcome).font(.callout.weight(.medium))
                    Spacer(minLength: 4)
                    Text(event.date, style: .time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help(event.date.formatted(date: .complete, time: .standard))
                }.contentShape(Rectangle()).onTapGesture { expanded.toggle() }
            }.help(expanded ? "눌러서 요청 상세를 접습니다." : "눌러서 전체 요청과 전달한 답변을 펼칩니다.")
            if !expanded {
                Text(event.summary).font(.system(.caption, design: .monospaced)).lineLimit(2)
                    .foregroundStyle(.secondary).padding(.leading, 16)
            }
        }
    }
}

struct CodexQuestionList: View {
    let session: AgentSession
    let openingTerminal: Bool
    let dismiss: (String) -> Void
    let reply: (String, String) async throws -> Void
    let reveal: () -> Void
    let beginReply: (String) -> Void
    let cancelAutomaticReply: (String) -> Void
    var drafts: QuestionReplyDrafts? = nil
    @StateObject private var actions = CodexQuestionActions()

    var body: some View {
        let questions = session.questions
        let _ = {
            if drafts == nil {
                actions.drafts.retain(Set(questions.map { QuestionReplyKey(sessionID: session.id, questionID: $0.id) }))
            }
        }()
        let _ = actions.update(dismiss: dismiss, reply: reply, reveal: reveal,
            beginReply: beginReply, cancelAutomaticReply: cancelAutomaticReply)
        CodexQuestionListDisplay(sessionID: session.id, questions: questions,
            connectionError: session.codexQuestionsError, observed: session.codexQuestionsObservedAt != nil,
            canReveal: session.canReveal, openingTerminal: openingTerminal, actions: actions,
            drafts: drafts ?? actions.drafts).equatable()
    }
}

@MainActor private final class CodexQuestionActions: ObservableObject, Equatable {
    let drafts = QuestionReplyDrafts()
    private var dismissHandler: ((String) -> Void)?
    private var replyHandler: ((String, String) async throws -> Void)?
    private var revealHandler: (() -> Void)?
    private var beginReplyHandler: ((String) -> Void)?
    private var cancelAutomaticReplyHandler: ((String) -> Void)?

    func update(dismiss: @escaping (String) -> Void, reply: @escaping (String, String) async throws -> Void,
                reveal: @escaping () -> Void, beginReply: @escaping (String) -> Void,
                cancelAutomaticReply: @escaping (String) -> Void) {
        dismissHandler = dismiss; replyHandler = reply; revealHandler = reveal
        beginReplyHandler = beginReply; cancelAutomaticReplyHandler = cancelAutomaticReply
    }
    func dismiss(_ id: String) { dismissHandler?(id) }
    func reply(_ id: String, _ answer: String) async throws { try await replyHandler?(id, answer) }
    func reveal() { revealHandler?() }
    func beginReply(_ id: String) { beginReplyHandler?(id) }
    func cancelAutomaticReply(_ id: String) { cancelAutomaticReplyHandler?(id) }
    nonisolated static func == (lhs: CodexQuestionActions, rhs: CodexQuestionActions) -> Bool { lhs === rhs }
}

// Observation timestamps and activity elsewhere in the session do not change
// this queue. Keep the editors (and their drafts) intact until its inputs change.
private struct CodexQuestionListDisplay: View, Equatable {
    let sessionID: String
    let questions: [QueuedQuestion]
    let connectionError: String?
    let observed: Bool
    let canReveal: Bool
    let openingTerminal: Bool
    let actions: CodexQuestionActions
    let drafts: QuestionReplyDrafts

    init(sessionID: String, questions: [QueuedQuestion], connectionError: String?, observed: Bool,
         canReveal: Bool, openingTerminal: Bool, actions: CodexQuestionActions, drafts: QuestionReplyDrafts? = nil) {
        self.sessionID = sessionID; self.questions = questions; self.connectionError = connectionError
        self.observed = observed; self.canReveal = canReveal; self.openingTerminal = openingTerminal
        self.actions = actions; self.drafts = drafts ?? actions.drafts
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack { queueHeading }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { queueHeading }
            }
            if let error = connectionError {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("질문 기록을 읽지 못했습니다. 연결 복구 후 자동 갱신하며, 터미널에서 직접 답할 수 있습니다.\n" + error)
                if !questions.isEmpty {
                    Text("마지막으로 수집한 질문입니다. 연결이 복구되면 갱신합니다.").font(.caption).foregroundStyle(.secondary)
                }
            } else if !observed {
                HStack { ProgressView().controlSize(.small); Text("Codex 질문 기록을 확인하고 있습니다…").font(.callout).foregroundStyle(.secondary) }
                    .help("이 Codex 대화에서 답변을 기다리는 질문을 불러오고 있습니다.")
            } else if questions.isEmpty {
                Text("답변을 기다리는 질문이 없습니다.").font(.callout).foregroundStyle(.secondary)
            }
            if !questions.isEmpty {
                if questions.contains(where: \.needsAnswer) && connectionError == nil {
                    Text("직접 선택하거나 입력하면 해당 질문의 자동 응답을 멈춥니다. 작성한 답변은 ‘답변 보내기’를 눌러 전달하세요.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(questions) { question in
                    QuestionReplyEditor(question: question, connectionError: connectionError,
                        canReveal: canReveal, openingTerminal: openingTerminal,
                        send: { answer in try await actions.reply(question.id, answer) }, dismiss: { actions.dismiss(question.id) }, reveal: actions.reveal,
                        beginReply: { actions.beginReply(question.id) }, cancelAutomaticReply: { actions.cancelAutomaticReply(question.id) },
                        draft: drafts.draft(sessionID: sessionID, questionID: question.id))
                        .id(QuestionReplyKey(sessionID: sessionID, questionID: question.id))
                    if question.id != questions.last?.id { Divider() }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var queueHeading: some View {
        Text("질문 대기열").font(.headline)
        Text("응답 대기 \(questions.filter(\.needsAnswer).count)건").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            .help("아직 답변을 보내지 않은 Codex 질문 수입니다. 작업 진행 상태와 별도로 유지됩니다.")
        if questions.contains(where: { $0.reply?.phase == .queued }) {
            Text("전달 대기 \(questions.filter { $0.reply?.phase == .queued }.count)건")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .help("답변을 접수했습니다. 각 질문에서 실제 전달 경로와 상태를 확인할 수 있습니다.")
        }
    }
}

struct QuestionReplyKey: Hashable {
    let sessionID: String
    let questionID: String
}

/// UI state belongs to the window, not to an offscreen lazy row. It never
/// supplies process identity, question contents or permission to the engine.
@MainActor final class QuestionReplyDrafts: ObservableObject, Equatable {
    private var entries: [QuestionReplyKey: QuestionReplyDraft] = [:]
    func draft(sessionID: String, questionID: String) -> QuestionReplyDraft {
        let key = QuestionReplyKey(sessionID: sessionID, questionID: questionID)
        if let draft = entries[key] { return draft }
        let draft = QuestionReplyDraft(); entries[key] = draft; return draft
    }
    func retain(_ keys: Set<QuestionReplyKey>) { entries = entries.filter { keys.contains($0.key) } }
    nonisolated static func == (lhs: QuestionReplyDrafts, rhs: QuestionReplyDrafts) -> Bool { lhs === rhs }
}

@MainActor final class QuestionReplyDraft: ObservableObject {
    @Published var selected = Set<Int>()
    @Published var customAnswer = ""
    @Published var submitting = false
    @Published var error: String?
}

struct QuestionReplyEditor: View {
    let question: QueuedQuestion
    let connectionError: String?
    let canReveal: Bool
    let openingTerminal: Bool
    let send: (String) async throws -> Void
    let dismiss: () -> Void
    let reveal: () -> Void
    let beginReply: () -> Void
    let cancelAutomaticReply: () -> Void
    @StateObject private var draft: QuestionReplyDraft
    @FocusState private var answerFocused: Bool
    init(question: QueuedQuestion, connectionError: String?, canReveal: Bool, openingTerminal: Bool,
         send: @escaping (String) async throws -> Void, dismiss: @escaping () -> Void,
         reveal: @escaping () -> Void, beginReply: @escaping () -> Void, cancelAutomaticReply: @escaping () -> Void,
         draft: QuestionReplyDraft? = nil) {
        self.question = question; self.connectionError = connectionError; self.canReveal = canReveal
        self.openingTerminal = openingTerminal; self.send = send; self.dismiss = dismiss; self.reveal = reveal
        self.beginReply = beginReply; self.cancelAutomaticReply = cancelAutomaticReply
        _draft = StateObject(wrappedValue: draft ?? QuestionReplyDraft())
    }
    private var answer: String {
        (question.options.enumerated().filter { draft.selected.contains($0.offset) }.map(\.element)
            + [draft.customAnswer.trimmingCharacters(in: .whitespacesAndNewlines)]).filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private var editing: Bool { question.reply == nil || question.reply?.canRetry == true }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.title).font(.callout.weight(.medium)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let automation = question.automation {
                QuestionAutomationStatus(automation: automation, questionTitle: question.title, cancel: cancelAutomaticReply)
            }
            if editing && connectionError == nil {
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    Toggle(isOn: Binding(get: { draft.selected.contains(index) }, set: { beginReply(); if $0 { draft.selected.insert(index) } else { draft.selected.remove(index) } })) {
                        Text(option).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }.toggleStyle(.checkbox).disabled(draft.submitting)
                        .help(draft.submitting ? AppHelp.sendingAnswer : (draft.selected.contains(index) ? "이 항목을 답변에서 뺍니다. 답변 보내기를 눌러야 전송됩니다." : "이 항목을 답변에 포함합니다. 여러 항목을 선택하거나 설명을 덧붙일 수 있습니다."))
                }
                if question.options.count > 1 {
                    Text("여러 항목을 함께 선택할 수 있습니다.").font(.caption).foregroundStyle(.secondary)
                }
                TextField(question.options.isEmpty ? "답변을 입력하세요" : "직접 답변하거나 설명을 덧붙이세요", text: Binding(get: { draft.customAnswer }, set: { beginReply(); draft.customAnswer = $0 }), axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...5).disabled(draft.submitting)
                    .focused($answerFocused)
                    .onChange(of: answerFocused) { _, focused in if focused { beginReply() } }
                    .accessibilityLabel("\(question.title) 직접 답변")
                    .help(draft.submitting ? AppHelp.sendingAnswer : "답변을 직접 쓰거나 선택한 항목에 설명을 덧붙입니다. 답변 보내기를 눌러야 전송됩니다.")
            } else if connectionError != nil && editing {
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    Text("\(index + 1). \(option)").font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let reply = question.reply {
                if reply.phase == .sending {
                    HStack { ProgressView().controlSize(.small); Text("답변을 보내고 있습니다…").font(.callout) }
                        .help(AppHelp.sendingAnswer)
                } else if reply.phase != .cancelled || question.automation == nil {
                    Label(reply.message, systemImage: reply.phase == .queued ? "clock.badge.checkmark" : (reply.phase == .cancelled ? "pause.circle" : "exclamationmark.triangle"))
                        .font(.callout).foregroundStyle(reply.phase == .cancelled ? Color.secondary : (reply.phase == .queued ? Color.primary : .orange))
                        .fixedSize(horizontal: false, vertical: true)
                        .help(reply.message)
                }
                if !editing { Text("답변: \(reply.answer)").font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            } else if let error = draft.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(error)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var actions: some View {
        if editing && connectionError == nil {
            Button("답변 보내기") {
                guard !draft.submitting else { return }
                draft.submitting = true; draft.error = nil
                let text = answer
                Task {
                    defer { draft.submitting = false }
                    do { try await send(text) } catch { draft.error = error.localizedDescription }
                }
            }.buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(answer.isEmpty || draft.submitting)
                .help(draft.submitting ? AppHelp.sendingAnswer : (answer.isEmpty ? "선택지를 고르거나 답변을 입력하면 보낼 수 있습니다." : "선택한 항목과 입력한 답변을 이 Codex 대화에 보냅니다. 전송 내용을 승인 내역에 저장합니다."))
        }
        Button(action: reveal) { Label(openingTerminal ? "여는 중…" : "터미널에서 답하기", systemImage: "arrow.up.forward.app") }
            .controlSize(.small).disabled(!canReveal || openingTerminal || draft.submitting)
            .help(draft.submitting ? AppHelp.sendingAnswer : (openingTerminal ? "해당 터미널을 열고 있습니다. 잠시 기다려주세요." : (canReveal ? "해당 터미널을 열고 강조 표시합니다." : "터미널 연결이 필요합니다. 연결 설정을 확인해주세요.")))
        Button("목록에서 정리", action: dismiss).controlSize(.small)
            .disabled(draft.submitting || question.reply?.phase == .sending)
            .help(draft.submitting || question.reply?.phase == .sending ? AppHelp.sendingAnswer : "이미 처리한 질문을 AutoApprove 목록에서 정리합니다. Codex에 답변을 보내지는 않습니다.")
    }
}

/// A Codex turn stopped at model capacity; the session's auto-approval sends the user's usual follow-up.
struct CapacityResumeStatus: View {
    let resume: CapacityResume
    let cancel: () -> Void
    var body: some View {
        content
    }
    private var content: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) { status; cancelButton }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) { status; cancelButton }
        }
    }
    @ViewBuilder private var status: some View {
        if resume.phase == .scheduled {
            TimelineView(.periodic(from: .now, by: 5)) { context in statusLabel(at: context.date) }
        } else {
            statusLabel(at: .now)
        }
    }
    private func statusLabel(at date: Date) -> some View {
        Label(message(at: date), systemImage: icon)
            .font(.caption).monospacedDigit().foregroundStyle(attention ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
            .help("자동 승인이 켜진 세션에서 ‘\(resume.message)’로 이어갑니다. 실패가 반복되면 대기 간격을 늘려 계속 재시도합니다. 같은 오류 화면의 입력을 반복하지 않으며 취소·일시정지·사용자 초안은 유지합니다.")
    }
    @ViewBuilder private var cancelButton: some View {
        if resume.canCancel {
            Button("자동 이어하기 취소", action: cancel).controlSize(.small)
                .help("이번 멈춤에는 메시지를 보내지 않습니다. 터미널에서 직접 이어서 진행할 수 있습니다.")
        }
    }
    private var attention: Bool { resume.phase == .review || resume.phase == .exhausted }
    private var icon: String {
        switch resume.phase {
        case .scheduled, .sending, .awaiting: return "arrow.clockwise"
        case .paused: return "pause.circle"
        case .review, .exhausted: return "exclamationmark.triangle"
        case .unavailable, .cancelled: return "minus.circle"
        }
    }
    private func message(at date: Date) -> String {
        let count = resume.limit > 0 ? "\(resume.attempt)/\(resume.limit)회" : "\(resume.attempt)번째 시도"
        switch resume.phase {
        case .scheduled:
            let seconds = max(0, Int(ceil((resume.deadline ?? date).timeIntervalSince(date))))
            return seconds > 0 ? "모델 용량 부족 · \(seconds)초 후 ‘\(resume.message)’ 전송 (\(count))" : "이어서 진행 요청을 준비하고 있습니다…"
        case .sending: return "이어서 진행 요청을 보내는 중입니다… (\(count))"
        case .awaiting: return "이어서 진행 요청을 보냈습니다 (\(count))"
        case .paused: return "전체 일시정지 중 · 재개하면 이어서 진행 요청을 보냅니다"
        case .unavailable: return "이 터미널에서는 자동 이어하기를 지원하지 않습니다 · 직접 이어서 진행해주세요"
        case .review: return "이어서 진행 요청의 전송을 확인하지 못했습니다 · 터미널을 확인해주세요"
        case .exhausted: return "모델 용량 부족이 계속되어 자동 이어하기를 멈췄습니다 · 직접 이어서 진행해주세요"
        case .cancelled: return "이번 멈춤의 자동 이어하기를 취소했습니다"
        }
    }
}

struct QuestionAutomationStatus: View {
    let automation: QuestionAutomation
    let questionTitle: String
    let cancel: () -> Void
    var body: some View {
        content
    }
    private var content: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) { status; cancelButton }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) { status; cancelButton }
        }
    }
    @ViewBuilder private var status: some View {
        if automation.phase == .scheduled {
                TimelineView(.periodic(from: .now, by: 1)) { context in statusLabel(at: context.date) }
        } else {
            statusLabel(at: .now)
        }
    }
    private func statusLabel(at date: Date) -> some View {
        Label(message(at: date), systemImage: automation.phase == .scheduled ? "clock" : "pause.circle")
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
    @ViewBuilder private var cancelButton: some View {
        if automation.canCancel {
            Button("자동 응답 취소", action: cancel).controlSize(.small)
                .accessibilityLabel("\(questionTitle) 자동 응답 취소")
                .help("이 질문의 자동 응답을 취소합니다. 다른 질문의 자동 응답은 계속되며, 이 질문에는 직접 답할 수 있습니다.")
        }
    }
    private func message(at date: Date) -> String {
        switch automation.phase {
        case .scheduled:
            let seconds = max(0, Int(ceil((automation.deadline ?? date).timeIntervalSince(date))))
            return seconds > 0 ? "\(seconds)초 후 자동 응답: \(automation.answer ?? "Yes")" : "자동 응답을 준비하고 있습니다…"
        case .paused: return "일시정지 중 · 재개하면 0.5초 후 자동 응답"
        case .editing: return "직접 답변 · 자동 응답 중지"
        case .cancelled: return "이번 질문의 자동 응답을 취소했습니다"
        case .restored: return "이전에 받은 질문 · 직접 확인해주세요"
        case .duplicate: return "같은 문구의 질문이 여러 개입니다 · 직접 확인해주세요"
        case .needsReview: return "질문 이후 메시지가 있습니다 · 이미 답했는지 확인해주세요"
        case .unavailable: return "연결 확인 중 · 자동 응답 대기"
        }
    }
}
