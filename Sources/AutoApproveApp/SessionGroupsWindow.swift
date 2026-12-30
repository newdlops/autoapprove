import SwiftUI
import Combine
import AutoApproveCore

/// Group membership and the active terminal are intentionally separate: a
/// stored conversation may be offline or its live identity may be unknown.
@MainActor struct SessionGroupsWindow: View {
    let engine: ApprovalEngine
    @StateObject private var viewUpdates = WindowViewUpdates()
    @State private var observed = false
    @State private var groups: [SessionGroup] = []
    @State private var live: [SessionGroupLiveSession] = []
    @State private var assignments: [SessionGroupAssignment] = []
    @State private var selectedID: UUID?
    @State private var name = ""
    @State private var loading = false
    @State private var error: String?
    @State private var notice: String?
    @State private var showTopology = false
    @State private var composeGroup: SessionGroup?
    @State private var permissionGroup: SessionGroup?
    @Environment(\.openWindow) private var openWindow
    private struct LeaderRepair {
        let group: SessionGroup
        let leader: UUID
        let child: UUID
        let target: SessionGroupLiveSession
    }
    @State private var leaderRepair: LeaderRepair?
    @State private var deleteConfirm = false
    @State private var bulkRunning = false
    @State private var bulkStopRequested = false
    @State private var bulkFailures: [String] = []
    init(engine: ApprovalEngine, initialSelection: UUID? = nil) {
        self.engine = engine
        _selectedID = State(initialValue: initialSelection)
    }
    private var store: SessionGroupStore { SessionGroupStore(directory: engine.paths.directory) }
    private var selected: SessionGroup? { groups.first { $0.id == selectedID } }

    var body: some View {
        VStack(spacing: 0) {
            if let error {
                HStack(alignment: .top) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button("닫기") { self.error = nil }
                }.font(.callout).padding(12)
                Divider()
            }
            HSplitView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("세션 그룹").font(.title2.weight(.semibold))
                        Spacer()
                        if loading { ProgressView().controlSize(.small).accessibilityLabel("세션 확인 중") }
                    }.padding(.horizontal, 16).padding(.top, 20)
                    Text("함께 작업할 Codex와 Claude Code 세션을 묶습니다.")
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16)
                    if groups.isEmpty {
                        Text("저장한 그룹이 없습니다").font(.headline).padding(16)
                        Spacer()
                    } else {
                        List(selection: $selectedID) {
                            ForEach(groups) { group in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.name).lineLimit(2).help(group.name)
                                    Text("세션 \(group.members.count)개").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 5).tag(group.id)
                            }
                        }.listStyle(.inset).disabled(loading)
                    }
                }.frame(minWidth: 210, idealWidth: 245, maxWidth: 300)
                Group {
                    if let group = selected { detail(group) }
                    else {
                        ContentUnavailableView {
                            Label("세션 그룹", systemImage: "person.2")
                        } description: {
                            Text("그룹을 선택하거나 새로 만들어 세션을 추가하세요.")
                        } actions: {
                            Button("새 그룹") { create() }.disabled(loading)
                        }
                    }
                }.frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            }
            if !bulkFailures.isEmpty {
                Divider()
                DisclosureGroup("갱신하지 못한 세션 \(bulkFailures.count)개") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(bulkFailures.enumerated()), id: \.offset) { _, text in
                                Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.padding(.vertical, 8)
                    }.frame(maxHeight: 130)
                }.padding(.horizontal, 12).padding(.vertical, 6)
            }
            if let notice {
                Divider()
                HStack {
                    Text(notice).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    if bulkRunning {
                        Button(bulkStopRequested ? "중단 요청됨" : "중단") { bulkStopRequested = true }
                            .disabled(bulkStopRequested).help("현재 세션의 조회가 끝나면 다음 세션부터 중단합니다.")
                    }
                }.padding(12)
            }
        }
        .sheet(isPresented: $showTopology) {
            if let group = selected {
                SessionTopologySheet(groups: groups, initialGroup: group.id) { next in
                    persist(next, message: "그룹 관계를 저장했습니다.")
                }
            }
        }
        .sheet(item: $permissionGroup) { group in
            GroupOSPermissionSheet(group: group) { kinds, allow in
                try await engine.applyGroupOSPermissions(group, kinds: kinds, allow: allow)
            }
        }
        .sheet(item: $composeGroup) { group in
            SessionGroupMessageSheet(group: group, engine: engine) {
                notice = "그룹 메시지를 로컬 수신함에 저장했습니다."
            }
        }
        .frame(minWidth: 700, minHeight: 480)
        .windowUpdates(viewUpdates, sources: [AnyPublisher<Void, Never>]())
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("새 그룹", systemImage: "plus") { create() }.disabled(loading)
                Button("새로고침", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(loading)
                    .help("현재 세션과 저장된 구성원의 연결을 다시 확인합니다.")
            }
        }
        .task(id: viewUpdates.isVisible) {
            if viewUpdates.isVisible { await viewUpdates.observeModels(engine) }
        }
        .task(id: viewUpdates.isVisible) {
            guard viewUpdates.isVisible else { return }
            if !observed { await refresh() }
            else { await refreshObservation() }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await refreshObservation()
            }
        }
        .onChange(of: selectedID) { _, id in name = groups.first { $0.id == id }?.name ?? ""; notice = nil; bulkFailures = [] }
        .confirmationDialog("선택한 터미널을 기존 그룹장에 연결할까요?", isPresented: Binding(
            get: { leaderRepair != nil }, set: { if !$0 { leaderRepair = nil } }), presenting: leaderRepair) { repair in
                Button("그룹장 연결 복구") { Task { await restoreLeader(repair) } }
                Button("취소", role: .cancel) {}
            } message: { repair in
                Text("\(repair.target.session.tty) · \(repair.target.conversationID ?? "")\n이 대화가 기존 그룹장 역할을 이어받습니다. 하위 구성원은 연결을 해제하고 작업 이력은 유지합니다.")
            }
        .confirmationDialog("이 그룹을 삭제할까요?", isPresented: $deleteConfirm) {
            Button("그룹 삭제", role: .destructive) { deleteSelected() }
        } message: { Text("그룹만 삭제하며 원본 세션과 대화는 유지됩니다.") }
    }

    private func detail(_ group: SessionGroup) -> some View {
        let matches = Dictionary(uniqueKeysWithValues: group.members.compactMap { member in
            SessionGroupMatching.match(member, in: live).map { (member.id, $0) }
        })
        let matchedSessions = Set(matches.values.map(\.id))
        let warnings = SessionGroupMatching.identityWarnings(group, live: live)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("그룹 이름").font(.headline)
                    HStack {
                        TextField("그룹 이름", text: $name).textFieldStyle(.roundedBorder)
                        Button("이름 저장") { rename(group) }.disabled(loading || name == group.name)
                    }
                }
                Button("관계 그래프…", systemImage: "arrow.triangle.branch") { showTopology = true }
                    .labelStyle(.iconOnly).disabled(loading).help("그룹과 구성원의 상하 연결을 편집합니다.")
                Menu {
                    Button("대화 그래프…", systemImage: "point.3.connected.trianglepath.dotted") { openWindow(id: "session-group-graph", value: group.id) }
                        .help("이 그룹의 연결선과 저장된 메시지를 독립 창에서 엽니다.")
                    Button("그룹 삭제", role: .destructive) { deleteConfirm = true }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("그룹 관리")
                    .help("그룹 관리 메뉴를 엽니다. 대화 그래프를 열거나 그룹을 삭제할 수 있습니다.")
            }
            Text(group.leaderMemberID == nil
                 ? "구성원의 역할 메뉴에서 그룹장을 한 명 이상 지정할 수 있습니다."
                 : "상위 구성원은 직속 구성원에게 작업을 지시하고 질문에 답할 수 있습니다. 관계 그래프에서 상위 구성원과 상위 그룹을 여러 개 지정할 수 있습니다. 작업을 받은 구성원은 권한 확인에서 멈추지 않도록 자동 승인이 켜집니다. 작업자가 응답을 마치면 결과 요약이 지시한 세션의 터미널에 입력됩니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("에이전트는 get_session_groups와 get_group_status로 구성원과 작업 상태를 확인합니다. 공유 서버는 자신의 대화 ID를 지정해야 할 수 있습니다. 상태는 새로고침할 때 확인합니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(group.leaderMemberIDs.isEmpty ? "구성원 \(group.members.count)개" : "구성원 \(group.members.count)개 · 그룹장 \(group.leaderMemberIDs.count)명").font(.headline)
                Spacer()
                Button("전체 세션 ID 갱신") { Task { await refreshAllIdentities(in: group) } }
                    .disabled(loading || group.members.isEmpty)
                    .help("모든 구성원을 조회합니다. 그룹장만 연결되지 않으면 같은 프로젝트·에이전트·설정 홈에 남은 유일한 미연결 대화를 그룹장에 연결합니다.")
            }
            HStack {
                Spacer()
                Button("그룹 OS 권한…") { permissionGroup = group }
                    .disabled(loading || group.members.isEmpty)
                Button("메시지 보내기…") { composeGroup = group }
                    .disabled(loading || group.members.filter { UUID(uuidString: $0.conversationID) != nil }.count < 2)
                Menu("세션 추가", systemImage: "plus") {
                    if live.isEmpty { Text(loading ? "확인 중…" : "추가할 실행 세션이 없습니다") }
                    ForEach(live) { candidate in
                        Button("\(candidate.session.agent.title) · \(candidate.session.displayedTerminalTitle) · \(candidate.session.project)") {
                            Task { await add(candidate, to: group) }
                        }.disabled(group.members.contains { SessionGroupMatching.match($0, in: live)?.id == candidate.id })
                    }
                }.disabled(loading)
            }
            if group.members.isEmpty {
                ContentUnavailableView("구성원이 없습니다", systemImage: "person.badge.plus", description: Text("세션 추가에서 현재 실행 중인 세션을 선택하세요."))
            } else {
                List(group.treeOrder) { entry in
                    let member = entry.member
                    let match = matches[member.id]
                    let connection = SessionGroupMatching.connection(member, in: live)
                    let retained = match == nil && SessionGroupMatching.showsLastConfirmedConversation(member, in: live)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .top) {
                            if group.isLeader(member.id) {
                                Image(systemName: "crown").foregroundStyle(.orange).accessibilityLabel("그룹장")
                            }
                            Text(member.title.isEmpty ? member.agent.title : member.title).font(.body.weight(.medium)).lineLimit(3)
                            Spacer(minLength: 8)
                            roleMenu(member, in: group)
                            Button("제거") { remove(member, from: group) }.disabled(loading)
                        }
                        Text("\(member.agent.title) · \(match != nil || retained ? "실행 중" : connection == nil ? "연결 확인 필요" : "대화 확인 필요") · \(roleText(member, in: group))")
                            .font(.caption).foregroundStyle(.secondary)
                            .help(retained ? "같은 탭에서 마지막으로 확인한 대화입니다. 메시지를 보낼 때 대상 대화를 다시 확인합니다." : "")
                        if let warning = warnings[member.id] {
                            Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                            if let connection { Text(connection.session.tty).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                        if group.isLeader(member.id) {
                            let targets = group.children(of: member.id).compactMap { child -> LeaderRepair? in
                                guard let target = matches[child.id],
                                      (try? SessionGroupMatching.restoringLeader(member.id, from: child.id, in: group, target: target)) != nil else { return nil }
                                return LeaderRepair(group: group, leader: member.id, child: child.id, target: target)
                            }
                            if !targets.isEmpty {
                                Menu("하위 구성원에서 그룹장 연결 복구…") {
                                    ForEach(targets, id: \.child) { item in
                                        Button("\(item.target.session.displayedTerminalTitle) · \(item.target.session.tty) · \(item.target.conversationID ?? "")") { leaderRepair = item }
                                    }
                                }.disabled(loading)
                            }
                        }
                        Text(viewUpdates.modelLabel(member)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        if let task = currentTask(member, in: group) {
                            Label(taskText(task), systemImage: task.question?.isPermission == true ? "hand.raised" : task.question != nil ? "questionmark.bubble" : task.status == .working ? "hourglass" : "checkmark.circle")
                                .font(.caption).foregroundStyle(task.deliveryError == nil && task.question == nil ? Color.secondary : Color.orange)
                                .lineLimit(2).help(task.deliveryError ?? task.question?.text ?? task.task)
                        }
                        Text(member.cwd).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                        HStack(alignment: .top) {
                            Text(member.conversationID.isEmpty ? "대화 ID 확인 필요" : member.conversationID)
                                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            Spacer(minLength: 8)
                            Button("세션 ID 갱신") { Task { await refreshIdentity(member, in: group) } }
                                .fixedSize().disabled(loading)
                                .help("Codex는 로컬 대화 기록과 MCP 호출, 탭 제목을 확인하고 필요하면 원래 탭에서 /status를 조회합니다. 조회가 보류되거나 실패하면 기존 ID를 유지합니다.")
                        }
                        if (member.conversationID.isEmpty || member.providerHome == nil), let match, match.conversationID != nil, match.providerHome != nil {
                            Button("현재 대화 연결") { Task { await bind(member, to: match, in: group) } }.disabled(loading)
                                .help("같은 실행 세션의 확인된 대화 ID를 그룹에 저장합니다.")
                        }
                        if (member.agent == .claude || (member.agent == .codex && member.providerHome != nil)), connection == nil {
                            Menu("새 대화로 교체…") {
                                let choices = live.filter { candidate in
                                    SessionGroupMatching.replacement(member, in: live, selected: candidate.id) != nil &&
                                        (member.agent != .claude || !matchedSessions.contains(candidate.id) || match?.id == candidate.id)
                                }
                                if choices.isEmpty { Text("같은 설정 홈과 프로젝트에 연결할 수 있는 \(member.agent.title) 대화가 없습니다") }
                                ForEach(choices) { target in
                                    Button("\(target.session.displayedTerminalTitle) · \(target.session.tty)") {
                                        Task { await replace(member, with: target, in: group) }
                                    }
                                }
                            }.disabled(loading).help("선택한 터미널의 대화 ID를 확인해 기존 구성원의 역할과 소속을 이어갑니다.")
                        }
                        if match == nil {
                            Menu("실행 중인 세션에 연결…") {
                                let choices = live.filter { $0.session.agent == member.agent }
                                if choices.isEmpty { Text("같은 도구의 실행 세션이 없습니다") }
                                ForEach(choices) { candidate in
                                    Button("\(candidate.session.displayedTerminalTitle) · \(candidate.session.project)") {
                                        Task { await reconnect(member, to: candidate, in: group) }
                                    }
                                }
                            }.disabled(loading)
                                .help("선택한 실행 세션의 대화 ID가 저장된 ID와 일치할 때만 연결합니다. ID가 없는 항목은 선택한 대화로 연결합니다.")
                        }
                    }.padding(.vertical, 5).padding(.leading, CGFloat(min(entry.depth, 6)) * 20)
                }.listStyle(.inset)
            }
        }.padding(20)
    }

    private func roleMenu(_ member: SessionGroupMember, in group: SessionGroup) -> some View {
        Menu {
            if group.isLeader(member.id) {
                Button("그룹장 해제") { clearLeader(member, in: group) }
            } else {
                Button("그룹장으로 지정") { makeLeader(member, in: group) }
            }
            Menu("상위 구성원") {
                ForEach(group.members.filter { $0.id != member.id }) { candidate in
                    let connected = group.parentIDs(of: member.id).contains(candidate.id)
                    Toggle(candidate.nickname ?? candidate.title, isOn: Binding(get: { connected }, set: { enabled in
                        do {
                            let updated = try group.linkingParent(candidate.id, to: member.id, connected: enabled)
                            _ = persist(groups.map { $0.id == group.id ? updated : $0 }, message: "상위 구성원을 변경했습니다.")
                        } catch { self.error = error.localizedDescription }
                    }))
                }
            }.disabled(group.members.count < 2)
        } label: { Image(systemName: "point.3.connected.trianglepath.dotted") }
            .menuStyle(.borderlessButton).fixedSize().disabled(loading)
            .accessibilityLabel("역할과 상위 구성원").help("그룹장과 상위 구성원을 지정합니다.")
    }

    private func roleText(_ member: SessionGroupMember, in group: SessionGroup) -> String {
        let parents = group.parentIDs(of: member.id).compactMap { id in group.members.first { $0.id == id } }
        let names = parents.map { $0.nickname ?? ($0.title.isEmpty ? $0.agent.title : $0.title) }
        if names.isEmpty { return group.isLeader(member.id) ? "그룹장" : "상위 구성원 없음" }
        return (group.isLeader(member.id) ? "그룹장 · 상위 " : "상위 ") + names.joined(separator: ", ")
    }

    private func currentTask(_ member: SessionGroupMember, in group: SessionGroup) -> SessionGroupAssignment? {
        SessionGroupOrchestration(assignments: assignments).current(groupID: group.id, workerMemberID: member.id)
    }

    private func taskText(_ task: SessionGroupAssignment) -> String {
        switch task.status {
        case .working:
            guard let question = task.question else { return "작업 중 · " + task.task }
            if question.isPermission {
                return (question.reportedAt == nil ? "승인 요청 보고 대기 · " : "지시한 세션의 위임 승인을 기다림 · ") + question.text
            }
            return (question.reportedAt == nil ? "질문 보고 대기 · " : "지시한 세션의 답을 기다림 · ") + question.text
        case .completed: return task.deliveryError == nil ? "완료 · 보고 전달 대기" : "완료 · 보고 전달 재시도 중"
        case .reported: return "완료 · 보고 전달됨"
        case .superseded: return task.task
        }
    }

    private func makeLeader(_ member: SessionGroupMember, in group: SessionGroup) {
        _ = persist(groups.map { $0.id == group.id ? group.addingLeader(member.id) : $0 }, message: "그룹장을 지정했습니다.")
    }

    private func clearLeader(_ member: SessionGroupMember, in group: SessionGroup) {
        let changed = group.removingLeader(member.id)
        _ = persist(groups.map { $0.id == group.id ? changed : $0 }, message: "선택한 구성원의 그룹장 역할을 해제했습니다.")
    }

    private func refreshIdentity(_ member: SessionGroupMember, in group: SessionGroup) async {
        guard !loading else { return }; loading = true; defer { loading = false }
        bulkFailures = []
        do {
            notice = "\(member.diagnosticLabel) · 세션 ID 조회 중…"
            let result = try await engine.refreshSessionGroupMemberID(groupID: group.id, memberID: member.id)
            groups = try store.load(); live = try await engine.sessionGroupSessions()
            await viewUpdates.refreshModels(engine, sessions: live)
            error = nil
            notice = result.changed ? "현재 세션 ID로 갱신했습니다." : "현재 세션 ID가 기존과 일치합니다."
        } catch { notice = nil; self.error = member.diagnosticLabel + " · " + error.localizedDescription }
    }

    private func refreshAllIdentities(in original: SessionGroup) async {
        guard !loading else { return }
        loading = true; bulkRunning = true; bulkStopRequested = false; bulkFailures = []; error = nil
        defer { loading = false; bulkRunning = false }
        let group: SessionGroup
        do {
            group = try await engine.refreshGroupTerminals(original)
            groups = try store.load()
        } catch { self.error = error.localizedDescription; return }
        let previous = Dictionary(uniqueKeysWithValues: original.members.map { ($0.id, $0) })
        var changed = 0, confirmed = 0, attempted = 0
        var merged = Set<UUID>()
        var failedLeader: UUID?
        var recoveredLeader = false
        for (index, member) in group.members.enumerated() {
            if bulkStopRequested || Task.isCancelled { break }
            if merged.contains(member.id) { attempted += 1; continue }
            notice = "\(group.name) · \(index + 1)/\(group.members.count) 조회 중 · \(member.diagnosticLabel)"
            do {
                let result = try await engine.refreshSessionGroupMemberID(groupID: group.id, memberID: member.id, expectedMember: member)
                if let duplicate = result.mergedMemberID { merged.insert(duplicate) }
                if result.changed || previous[member.id]?.conversationID != member.conversationID || previous[member.id]?.runtimeID != member.runtimeID { changed += 1 } else { confirmed += 1 }
            } catch {
                if group.isLeader(member.id) { failedLeader = member.id }
                bulkFailures.append("\(member.diagnosticLabel) · \(error.localizedDescription)")
            }
            attempted += 1
        }
        if !bulkStopRequested, !Task.isCancelled, bulkFailures.count == 1, let leaderID = failedLeader {
            do {
                let observed = try await engine.sessionGroupSessions()
                let saved = try store.load()
                if !bulkStopRequested, !Task.isCancelled, let current = saved.first(where: { $0.id == group.id }),
                   let target = SessionGroupMatching.remainingLeaderCandidate(leaderID, group: current, groups: saved, live: observed) {
                    let result = try await engine.refreshSessionGroupMemberID(groupID: group.id, memberID: leaderID,
                        expectedGroup: current, selectedReplacement: target.id, expectedConversationID: target.conversationID,
                        expectedRuntimeID: target.id, remainingLeaderOnly: true)
                    if result.changed { changed += 1 } else { confirmed += 1 }
                    recoveredLeader = true
                    bulkFailures.removeAll()
                }
            } catch { bulkFailures = [(group.members.first { $0.id == leaderID }?.diagnosticLabel ?? leaderID.uuidString) + " · 그룹장 복구 · " + error.localizedDescription] }
        }
        do { live = try await engine.sessionGroupSessions(); groups = try store.load() }
        catch { self.error = "조회 결과를 다시 표시하지 못했습니다. " + error.localizedDescription }
        await viewUpdates.refreshModels(engine, sessions: live)
        let remaining = group.members.count - attempted
        notice = "\(group.name) · ID 변경 \(changed)개 · 기존 ID 확인 \(confirmed)개 · 보류·실패 \(bulkFailures.count)개" + (merged.isEmpty ? "" : " · 중복 정리 \(merged.count)개") + (recoveredLeader ? " · 그룹장 자동 복구" : "") + (remaining > 0 ? " · 미조회 \(remaining)개 (중단)" : "")
    }

    private func refreshObservation() async {
        guard !loading else { return }
        do {
            let originalGroups = groups
            let observed = try await engine.sessionGroupSessions()
            guard !loading, !Task.isCancelled else { return }
            let directory = engine.paths.directory
            let saved = try await Task.detached(priority: .utility) { try SessionGroupStore(directory: directory).load() }.value
            try Task.checkCancellation()
            guard !loading, groups == originalGroups else { return }
            let tasks = try engine.sessionGroupAssignments()
            if !live.elementsEqual(observed, by: { $0.hasSamePresentation(as: $1) }) { live = observed }
            if groups != saved { groups = saved }
            if assignments != tasks { assignments = tasks }
        } catch { /* Keep the last observation; explicit refresh reports errors. */ }
    }

    private func refresh() async {
        guard !loading else { return }; loading = true; defer { loading = false }
        do {
            let sessions = try await engine.sessionGroupSessions()
            try Task.checkCancellation()
            let directory = engine.paths.directory
            let saved = try await Task.detached(priority: .utility) { try SessionGroupStore(directory: directory).load() }.value
            try Task.checkCancellation()
            groups = saved; live = sessions; assignments = try engine.sessionGroupAssignments(); error = nil
            await viewUpdates.refreshModels(engine, sessions: sessions)
            observed = true
            if let id = selectedID, !groups.contains(where: { $0.id == id }) { selectedID = nil }
            if let id = selectedID, name.isEmpty { name = groups.first { $0.id == id }?.name ?? "" }
            notice = "현재 세션과 저장된 그룹을 확인했습니다."
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
    private func persist(_ next: [SessionGroup], message: String) -> Bool {
        do {
            let before = groups
            try store.save(next, expected: groups); groups = try store.load(); error = nil; notice = message
            engine.refreshSessionGroupBadges()
            // A new group, or members added to one, gets a single request to name the members by role.
            for group in groups {
                let known = Set(before.first { $0.id == group.id }?.members.map(\.id) ?? [])
                let added = group.members.map(\.id).filter { !known.contains($0) }
                if !added.isEmpty { _ = try? engine.requestSessionGroupNicknames(groupID: group.id, memberIDs: added) }
            }
            return true
        }
        catch { self.error = error.localizedDescription; return false }
    }
    private func create() {
        let group = SessionGroup(name: "새 그룹")
        if persist(groups + [group], message: "그룹을 만들었습니다.") { selectedID = group.id; name = group.name }
    }
    private func rename(_ group: SessionGroup) {
        var changed = group; changed.name = name
        if persist(groups.map { $0.id == group.id ? changed : $0 }, message: "그룹 이름을 저장했습니다.") { name = selected?.name ?? name }
    }
    private func add(_ candidate: SessionGroupLiveSession, to group: SessionGroup) async {
        guard !loading else { return }; loading = true; defer { loading = false }
        do {
            let current = try await engine.sessionGroupSessions(); live = current
            groups = try store.load()
            guard let fresh = current.first(where: { $0.id == candidate.id }), fresh.conversationID == candidate.conversationID,
                  fresh.session.cwd == candidate.session.cwd, fresh.session.agent == candidate.session.agent,
                  let latest = groups.first(where: { $0.id == group.id }) else {
                throw AppError.message("세션 또는 그룹이 변경되었습니다. 현재 목록을 다시 확인해주세요.")
            }
            guard !latest.members.contains(where: { SessionGroupMatching.match($0, in: current)?.id == fresh.id }) else { return }
            let owners = latest.members.filter { SessionGroupMatching.ownsTerminal($0, fresh) }
            guard owners.count <= 1 else { throw AppError.message("같은 터미널에 연결된 구성원을 먼저 확인해주세요.") }
            if let owner = owners.first {
                _ = try await engine.refreshSessionGroupMemberID(groupID: latest.id, memberID: owner.id, expectedMember: owner,
                    expectedConversationID: fresh.conversationID, expectedRuntimeID: fresh.id)
                groups = try store.load()
                notice = "기존 구성원의 대화 ID를 갱신했습니다."
                return
            }
            var changed = latest; changed.members.append(fresh.member)
            _ = persist(groups.map { $0.id == latest.id ? changed : $0 }, message: "세션을 그룹에 추가했습니다.")
        } catch { self.error = error.localizedDescription }
    }
    private func restoreLeader(_ repair: LeaderRepair) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            try await engine.restoreGroupLeader(repair.group, leaderID: repair.leader, childID: repair.child, target: repair.target)
            groups = try store.load()
            notice = "선택한 대화를 기존 그룹장에 연결했습니다."
        } catch { self.error = error.localizedDescription }
    }

    private func remove(_ member: SessionGroupMember, from group: SessionGroup) {
        let changed = group.removing(member.id)
        _ = persist(groups.map { $0.id == group.id ? changed : $0 },
                    message: group.isLeader(member.id) ? "선택한 그룹장을 그룹에서 제거했습니다." : "그룹에서 세션을 제거했습니다. 하위 구성원은 제거한 세션의 상위로 옮겼습니다.")
    }
    private func bind(_ member: SessionGroupMember, to candidate: SessionGroupLiveSession, in group: SessionGroup) async {
        guard !loading else { return }; loading = true; defer { loading = false }
        do {
            let current = try await engine.sessionGroupSessions(); live = current
            guard let latest = groups.first(where: { $0.id == group.id }), latest.members.contains(member),
                  let fresh = SessionGroupMatching.match(member, in: current), fresh.id == candidate.id,
                  fresh.conversationID != nil, fresh.providerHome != nil,
                  fresh.conversationID == candidate.conversationID, fresh.providerHome == candidate.providerHome else {
                throw AppError.message("현재 대화 연결이 변경되었습니다. 새로고침 후 다시 확인해주세요.")
            }
            let updated = member.updatingConnection(from: fresh)
            var changed = latest; changed.members = latest.members.map { $0.id == member.id ? updated : $0 }
            _ = persist(groups.map { $0.id == latest.id ? changed : $0 }, message: "현재 대화 연결을 저장했습니다.")
        } catch { self.error = error.localizedDescription }
    }
    private func replace(_ member: SessionGroupMember, with target: SessionGroupLiveSession, in group: SessionGroup) async {
        guard !loading else { return }; loading = true; defer { loading = false }
        do {
            _ = try await engine.refreshSessionGroupMemberID(groupID: group.id, memberID: member.id, expectedGroup: group, selectedReplacement: target.id, expectedConversationID: target.conversationID)
            groups = try store.load(); live = try await engine.sessionGroupSessions()
            await viewUpdates.refreshModels(engine, sessions: live)
            error = nil; notice = "기존 구성원을 선택한 대화에 연결했습니다."
        } catch { self.error = error.localizedDescription }
    }

    private func reconnect(_ member: SessionGroupMember, to candidate: SessionGroupLiveSession, in group: SessionGroup) async {
        guard !loading else { return }; loading = true; defer { loading = false }
        do {
            let current = try await engine.sessionGroupSessions(); live = current
            guard let latest = groups.first(where: { $0.id == group.id }), latest.members.contains(member),
                  let fresh = current.first(where: { $0.id == candidate.id }), fresh.session.agent == member.agent,
                  let id = fresh.conversationID.flatMap(UUID.init(uuidString:)), let home = fresh.providerHome,
                  fresh.conversationID == candidate.conversationID, fresh.providerHome == candidate.providerHome else {
                throw AppError.message("선택한 실행 세션의 대화 ID와 설정 홈을 확인하지 못했습니다. 새로고침 후 다시 시도해주세요.")
            }
            if !member.conversationID.isEmpty {
                guard UUID(uuidString: member.conversationID) == id,
                      member.providerHome == nil || member.providerHome == home else {
                    throw AppError.message("선택한 세션은 저장된 대화와 다릅니다. 원래 대화를 선택해주세요.")
                }
            }
            let updated = member.updatingConnection(from: fresh)
            var changed = latest; changed.members = latest.members.map { $0.id == member.id ? updated : $0 }
            _ = persist(groups.map { $0.id == latest.id ? changed : $0 }, message: "선택한 현재 대화에 연결했습니다.")
        } catch { self.error = error.localizedDescription }
    }
    private func deleteSelected() {
        guard let id = selectedID else { return }
        let remaining = groups.filter { $0.id != id }.map { group in
            var group = group
            group.parentGroupIDs.removeAll { $0 == id }
            return group
        }
        if persist(remaining, message: "그룹을 삭제했습니다.") { selectedID = nil }
    }
}

@MainActor struct GroupOSPermissionSheet: View {
    let group: SessionGroup
    let apply: (Set<OSPermissionKind>, Bool) async throws -> [GroupOSPermissionResult]
    @Environment(\.dismiss) private var dismiss
    @State private var kinds = Set<OSPermissionKind>()
    @State private var allow = true
    @State private var applying = false
    @State private var results: [GroupOSPermissionResult]?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("그룹 OS 권한").font(.title2.weight(.semibold))
            Text("\(group.name) · 구성원 \(group.members.count)개")
                .font(.callout).foregroundStyle(.secondary)
            if let results {
                let changed = results.filter { $0.outcome == .changed }.count
                let skipped = results.filter { $0.outcome == .skipped }.count
                Text("변경 \(changed)개 · 이미 설정됨 \(results.count - changed - skipped)개 · 미적용 \(skipped)개")
                    .font(.headline)
                List(results) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.member)
                        Text(row.detail).font(.callout)
                            .foregroundStyle(row.outcome == .skipped ? Color.orange : Color.secondary)
                    }.padding(.vertical, 3)
                }.frame(height: 220)
            } else {
                Text("선택한 권한을 현재 연결된 구성원의 OS 권한 정책에 적용합니다. 자동 승인은 각 세션에 등록한 앱과 직접 연결한 요청에 적용됩니다.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker("변경 방식", selection: $allow) {
                    Text("허용 추가").tag(true)
                    Text("허용 해제").tag(false)
                }.pickerStyle(.segmented).disabled(applying)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading, spacing: 10) {
                    ForEach(OSPermissionKind.automaticCases, id: \.self) { kind in
                        Toggle(kind.title, isOn: Binding(get: { kinds.contains(kind) }, set: { selected in
                            if selected { kinds.insert(kind) } else { kinds.remove(kind) }
                        })).toggleStyle(.checkbox)
                    }
                }.disabled(applying)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if applying {
                    ProgressView().controlSize(.small)
                    Text("구성원 연결 확인 중…").font(.callout)
                }
                Spacer()
                if results != nil {
                    Button("다시 설정") { results = nil; error = nil }
                    Button("완료") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("취소") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                    Button("그룹 전체에 적용") {
                        applying = true; error = nil
                        Task {
                            defer { applying = false }
                            do { results = try await apply(kinds, allow) }
                            catch { self.error = error.localizedDescription }
                        }
                    }.keyboardShortcut(.defaultAction).disabled(kinds.isEmpty || applying)
                }
            }
        }
        .padding(24).frame(width: 460)
        .interactiveDismissDisabled(applying)
    }
}

@MainActor private struct SessionGroupMessageSheet: View {
    let group: SessionGroup
    let engine: ApprovalEngine
    let onSent: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sender: UUID?
    @State private var recipient: UUID?
    @State private var text = ""
    @State private var expectsReply = true
    @State private var error: String?

    private var members: [SessionGroupMember] {
        group.members.filter { UUID(uuidString: $0.conversationID) != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("그룹 메시지 보내기").font(.headline)
            Picker("보내는 세션", selection: $sender) {
                Text("세션 선택").tag(nil as UUID?)
                ForEach(members) { member in
                    Text(member.title).tag(Optional(member.id))
                }
            }
            Picker("받는 세션", selection: $recipient) {
                Text("세션 선택").tag(nil as UUID?)
                ForEach(members.filter { $0.id != sender }) { member in
                    Text(member.title).tag(Optional(member.id))
                }
            }
            .onChange(of: sender) { _, value in
                if value == recipient { recipient = nil }
            }
            Toggle("응답 받기", isOn: $expectsReply)
            GroupBox("메시지 본문") {
                TextEditor(text: $text)
                    .frame(minHeight: 120, maxHeight: 190)
                    .accessibilityLabel("메시지 본문")
            }
            if text.count > 4000 { Text("메시지는 4000자까지 보낼 수 있습니다.").foregroundStyle(.red) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("보내기") { send() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(sender == nil || recipient == nil || sender == recipient ||
                              text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 4000)
            }
        }
        .padding(24)
        .frame(width: 490)
    }

    private func send() {
        guard let sender, let recipient else { return }
        do {
            _ = try engine.queueSessionGroupMessage(groupID: group.id, senderID: sender, recipientID: recipient,
                                                    text: text, expectsReply: expectsReply)
            onSent()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor struct SessionTopologySheet: View {
    struct Node: Identifiable {
        let id: UUID
        let name: String
        let parents: [UUID]
    }

    let groups: [SessionGroup]
    let initialGroup: UUID
    let save: ([SessionGroup]) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var groupMode = true
    @State private var focusID: UUID?
    @State private var editError: String?

    var body: some View {
        let group = groups.first { $0.id == initialGroup }
        let nodes: [Node] = groupMode ? groups.map { Node(id: $0.id, name: $0.name, parents: $0.parentGroupIDs) }
            : group?.members.map { Node(id: $0.id, name: $0.nickname ?? ($0.title.isEmpty ? $0.agent.title : $0.title), parents: group?.parentIDs(of: $0.id) ?? []) } ?? []
        let focus = nodes.first { $0.id == focusID } ?? nodes.first { $0.id == initialGroup } ?? nodes.first
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("관계 그래프").font(.title2.bold())
                Spacer()
                Picker("관계 보기", selection: $groupMode) {
                    Text("그룹 간").tag(true)
                    Text("구성원 간").tag(false)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 180)
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let focus {
                HStack(spacing: 12) {
                    ScrollViewReader { reader in
                        ScrollView([.horizontal, .vertical]) { diagram(nodes, selected: focus.id) }
                            .onAppear { reader.scrollTo(focus.id, anchor: .center) }
                            .onChange(of: focus.id) { _, id in reader.scrollTo(id, anchor: .center) }
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("선택한 노드", selection: Binding(get: { focus.id }, set: { focusID = $0 })) {
                            ForEach(nodes) { node in Text(node.name).tag(node.id) }
                        }.labelsHidden().help(focus.name)
                        Text(groupMode ? "상위 그룹" : "상위 구성원").font(.subheadline)
                        if nodes.count == 1 { Text("연결할 대상이 없습니다.").foregroundStyle(.secondary) }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(nodes.filter { $0.id != focus.id }) { parent in
                                    Toggle(parent.name, isOn: Binding(get: { focus.parents.contains(parent.id) }, set: { enabled in
                                        do {
                                            let id = groupMode ? focus.id : initialGroup
                                            guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
                                            var next = groups
                                            next[index] = try groupMode ? next[index].linkingGroupParent(parent.id, connected: enabled)
                                                : next[index].linkingParent(parent.id, to: focus.id, connected: enabled)
                                            editError = save(next) ? nil : "변경을 저장하지 못했습니다. 최신 그룹 상태를 확인해주세요."
                                        } catch { editError = error.localizedDescription }
                                    })).toggleStyle(.checkbox).lineLimit(2).help(parent.name)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.frame(width: 158)
                }
                Text("화살표는 상위에서 하위로 향합니다. 노드를 선택해 상위 연결을 변경하세요.").font(.caption).foregroundStyle(.secondary)
            } else { ContentUnavailableView("연결할 구성원이 없습니다", systemImage: "person.2") }
            if let editError { Text(editError).font(.callout).foregroundStyle(.red) }
        }.padding(16).frame(minWidth: 580, idealWidth: 730, minHeight: 340, idealHeight: 490)
            .onChange(of: groupMode) { _, _ in focusID = nil; editError = nil }
    }

    private func diagram(_ nodes: [Node], selected: UUID) -> some View {
        let radius = nodes.count == 1 ? 0 : max(108, CGFloat(nodes.count) * 118 / (2 * .pi))
        let width = radius * 2 + 124, height = radius * 2 + 62
        let points = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { index, node in
            let angle = Double(index) * 2 * .pi / Double(nodes.count) - .pi / 2
            return (node.id, CGPoint(x: width / 2 + radius * cos(angle), y: height / 2 + radius * sin(angle)))
        })
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for child in nodes {
                    for parent in child.parents {
                        guard let a = points[parent], let b = points[child.id] else { continue }
                        let angle = atan2(b.y - a.y, b.x - a.x)
                        let dx = cos(angle), dy = sin(angle)
                        let inset = min(53 / max(abs(dx), 0.001), 15 / max(abs(dy), 0.001)) + 2
                        let tip = CGPoint(x: b.x - dx * inset - dy * 4, y: b.y - dy * inset + dx * 4)
                        var path = Path()
                        path.move(to: CGPoint(x: a.x + dx * inset - dy * 4, y: a.y + dy * inset + dx * 4))
                        path.addLine(to: tip)
                        for side: CGFloat in [-1, 1] {
                            path.move(to: tip)
                            path.addLine(to: CGPoint(x: tip.x - 8 * dx - side * 4 * dy, y: tip.y - 8 * dy + side * 4 * dx))
                        }
                        let active = selected == child.id || selected == parent
                        context.stroke(path, with: .color(active ? .accentColor : .secondary.opacity(0.6)), lineWidth: active ? 2 : 1)
                    }
                }
            }.accessibilityHidden(true)
            ForEach(nodes) { node in
                Button { focusID = node.id } label: {
                    Text(node.name).lineLimit(1).frame(width: 92, height: 23)
                }.buttonStyle(.bordered).tint(node.id == selected ? .accentColor : .secondary)
                    .help(node.name).accessibilityAddTraits(node.id == selected ? .isSelected : [])
                    .id(node.id).position(points[node.id] ?? .zero)
            }
        }.frame(width: width, height: height)
    }
}
