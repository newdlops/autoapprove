import SwiftUI
import AutoApproveCore

struct SessionProfilesWindow: View {
    @ObservedObject var controller:SessionProfilesController
    @State private var readWindowLayout=false
    var body:some View {
        VStack(spacing:0) {
            if let error=controller.error {
                HStack(alignment:.top,spacing:10) {
                    Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
                    Spacer(minLength:4)
                    Button("닫기") {controller.error=nil}.help("오류 안내를 닫습니다.")
                }.font(.callout).padding(12)
                Divider()
            }
            HSplitView {
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        Text("세션 프로필").font(.title2.weight(.semibold))
                        Spacer(minLength:4)
                        if controller.loading {ProgressView().controlSize(.small).accessibilityLabel("프로필 불러오는 중")}
                    }.padding(.horizontal,16).padding(.top,20)
                    Text("작업 폴더와 CLI, 이어갈 대화를 파일로 저장합니다.").font(.callout).foregroundStyle(.secondary).padding(.horizontal,16)
                    Toggle("창·탭 배치도 저장",isOn:$readWindowLayout)
                        .toggleStyle(.checkbox).padding(.horizontal,16).disabled(controller.busy)
                        .help("확인 가능한 창과 탭의 순서를 함께 저장합니다.")
                    if !controller.profiles.isEmpty {
                        Picker("초기화 후 자동저장", selection: Binding(get: { controller.autosaveProfileID }, set: controller.selectAutosaveProfile)) {
                            Text("사용 안 함").tag(nil as UUID?)
                            ForEach(controller.profiles) { profile in Text(profile.name).lineLimit(1).tag(Optional(profile.id)) }
                        }
                        .padding(.horizontal,16).disabled(controller.busy || controller.loading)
                        .help("대화 초기화 후 새 세션 ID를 확인하면 선택한 프로필의 해당 세션을 갱신합니다.")
                    }
                    if controller.profiles.isEmpty {
                        VStack(alignment:.leading,spacing:8) {
                            Text(controller.loading ? "프로필을 불러오고 있습니다…":"저장한 프로필이 없습니다").font(.headline)
                            Text("현재 에이전트 창을 불러와 첫 프로필을 만드세요.").font(.callout).foregroundStyle(.secondary)
                        }.padding(16)
                        Spacer()
                    } else {
                        List(selection:$controller.selectedID) {
                            ForEach(controller.profiles) {profile in
                                VStack(alignment:.leading,spacing:5) {
                                    Text(profile.name).font(.body.weight(.medium)).lineLimit(2).help(profile.name)
                                    Text("세션 \(profile.entries.count)개").font(.caption).foregroundStyle(.secondary)
                                    Text(profile.savedAt.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical,6).tag(profile.id)
                            }
                        }.listStyle(.inset).disabled(controller.busy || controller.loading)
                    }
                }.frame(minWidth:210,idealWidth:245,maxWidth:300)
                Group {
                    if let profile=controller.selected {detail(profile)}
                    else {
                        ContentUnavailableView {
                            Label("창별 대화를 다시 여세요",systemImage:"terminal")
                        } description: {
                            Text("현재 세션을 프로필로 저장하면 재부팅 뒤 같은 폴더에서 CLI를 열 수 있습니다. 대화 ID를 저장하면 해당 대화를 이어갑니다.")
                        } actions: {
                            Button("현재 세션으로 새 프로필") {Task {await controller.captureCurrent(readWindowLayout:readWindowLayout)}}.disabled(controller.busy)
                        }
                    }
                }.frame(minWidth:400,maxWidth:.infinity,maxHeight:.infinity)
            }
            if controller.busy || controller.message != nil {
                Divider()
                HStack(spacing:10) {
                    if controller.busy {ProgressView().controlSize(.small)}
                    Text(controller.message ?? "현재 창의 대화 정보를 확인하고 있습니다…").font(.callout).textSelection(.enabled)
                    Spacer(minLength:0)
                    if let task = controller.restoreTask {
                        Button("복원 중단", action:controller.cancelRestore)
                            .disabled(task.isCancelled)
                            .help("남은 항목의 복원을 중단합니다.")
                    }
                }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
            }
        }.frame(minWidth:700,minHeight:480)
        .toolbar {
            ToolbarItemGroup(placement:.primaryAction) {
                Button {Task {await controller.captureCurrent(readWindowLayout:readWindowLayout)}} label: {Label("새 프로필",systemImage:"plus")}
                    .keyboardShortcut("n").disabled(controller.busy).help("현재 Mac의 에이전트 창을 새 프로필 파일로 저장합니다.")
                Button("가져오기",systemImage:"square.and.arrow.down") {controller.importProfile()}.disabled(controller.busy)
                    .help("저장한 세션 프로필 JSON 파일을 가져옵니다. 실행 전에 내용을 확인합니다.")
                Button("프로필 폴더",systemImage:"folder") {Task {await controller.openFolder()}}
                    .help("프로필별로 저장된 JSON 파일을 Finder에서 엽니다.")
                Button("새로고침",systemImage:"arrow.clockwise") {Task {await controller.reload()}}.disabled(controller.busy || controller.loading)
                    .help("프로필 파일 목록을 다시 읽습니다.")
            }
        }
        .task {await controller.reload()}
        .onReceive(NotificationCenter.default.publisher(for: TerminalProfileStore.didAutosave).receive(on: RunLoop.main)) { update in
            if update.object as? String == controller.profileDirectory { Task { await controller.reload() } }
        }
        .sheet(item:$controller.draft) {draft in
            SessionProfileEditor(draft:draft,resolve:{try await controller.resolveConversation(draftID:draft.id,rowID:$0)},save:controller.save,cancel:{controller.draft=nil})
        }
    }
    private func detail(_ profile:TerminalSessionProfile) -> some View {
        let visible = controller.visibleEntries
        let selectedCount = visible.reduce(0) { $0 + (controller.selectedEntries.contains($1.id) ? 1 : 0) }
        return VStack(alignment:.leading,spacing:12) {
            HStack(alignment:.top) {
                VStack(alignment:.leading,spacing:6) {
                    Text(profile.name).font(.title2.weight(.semibold)).lineLimit(3).textSelection(.enabled)
                    Text("세션 \(profile.entries.count)개 · \(profile.savedAt.formatted(date:.abbreviated,time:.shortened)) 저장")
                        .font(.callout).foregroundStyle(.secondary)
                    if !profile.terminalLayoutSummary.isEmpty {Text(profile.terminalLayoutSummary).font(.callout).foregroundStyle(.secondary)}
                }
                Spacer(minLength:8)
                Menu {
                    Button("프로필 편집") {controller.edit(profile)}
                    Button("현재 창으로 갱신…") {Task {await controller.captureCurrent(replacing:profile,readWindowLayout:readWindowLayout)}}
                    Button("파일 내보내기…") {controller.export(profile)}
                    Button("Finder에서 파일 보기") {controller.reveal(profile)}
                    Divider()
                    Button("휴지통으로 이동",role:.destructive) {Task {await controller.trash(profile)}}
                } label: {Image(systemName:"ellipsis.circle")}.menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("프로필 관리").help("이름·대화 편집, 현재 창으로 갱신, 파일 내보내기 또는 휴지통 이동")
                    .disabled(controller.busy)
            }
            entryControls(profile, visibleCount: visible.count, selectedCount: selectedCount)
            if visible.isEmpty {
                ContentUnavailableView {
                    Label("조건에 맞는 세션이 없습니다",systemImage:"line.3.horizontal.decrease.circle")
                } description: {Text("창·도구·레포 또는 검색어를 바꿔보세요.")}
                actions: {Button("필터 초기화") {controller.entryFilter = .init()}.disabled(controller.busy)}
            } else {List(visible) {entry in
                VStack(alignment:.leading,spacing:6) {
                    Toggle(isOn:Binding(get:{controller.selectedEntries.contains(entry.id)},set:{if $0 {controller.selectedEntries.insert(entry.id)} else {controller.selectedEntries.remove(entry.id)}})) {
                        Text(entry.title.isEmpty ? entry.agent:entry.title).font(.body.weight(.medium)).lineLimit(2)
                    }.toggleStyle(.checkbox).disabled(controller.busy || controller.loading)
                        .accessibilityLabel("\(entry.agentTitle) · \(entry.title) · \(SessionProfileEntryFilter.windowPosition(entry)) · \(entry.cwd)")
                    Text("\(entry.agentTitle) · \(entry.host == .iterm ? "iTerm2":"Terminal") · \(SessionProfileEntryFilter.windowPosition(entry))")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(entry.cwd).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled).help(entry.cwd)
                    Text(entry.executionSettings.map { "실행 설정: " + $0.summary } ?? "실행 설정: CLI 설정 유지")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    Label {
                        Text(entry.resumesConversation ? "저장한 대화 이어가기":"새 CLI 실행 · 이전 대화는 복원하지 않음")
                            .foregroundStyle(entry.resumesConversation ? Color.secondary:Color.primary)
                    } icon: {
                        Image(systemName:entry.resumesConversation ? "bubble.left":"terminal")
                            .foregroundStyle(entry.resumesConversation ? Color.secondary:Color.orange)
                    }.font(.caption)
                    DisclosureGroup("대화·창 정보") {
                        VStack(alignment:.leading,spacing:4) {
                            if !entry.terminalTabSummary.isEmpty {Text(entry.terminalTabSummary).help(entry.terminalTabSummary)}
                            if let home=entry.providerHome {Text("CLI 설정 폴더: "+home).textSelection(.enabled)}
                            if entry.resumesConversation {Text(entry.conversationID).font(.system(.caption,design:.monospaced)).textSelection(.enabled)}
                            else {Text("새 CLI 실행")}
                            if let previous = entry.recoveredFromConversationID {
                                Text("복구 전 ID · "+previous).textSelection(.enabled)
                            }
                        }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }.font(.caption).foregroundStyle(.secondary)
                    if let result=controller.results[entry.id] {
                        Label(result.detail,systemImage:result.phase == .opened ? "checkmark.circle":result.phase == .alreadyOpen ? "arrow.uturn.forward.circle":"exclamationmark.triangle")
                            .font(.callout).foregroundStyle(result.phase == .failed ? Color.red:Color.primary)
                    }
                }.padding(.vertical,8)
            }.listStyle(.inset).padding(.horizontal,-8)}
            Divider()
            HStack(spacing:10) {
                Button(selectedCount == visible.count ? "표시 항목 해제":"표시 항목 선택") {
                    controller.selectVisible(selectedCount != visible.count)
                }.disabled(controller.busy || controller.loading || controller.resolvingRepositories || visible.isEmpty)
                Spacer(minLength:4)
                Button("선택한 \(selectedCount)개 복원") {Task {await controller.restoreSelection()}}
                    .keyboardShortcut("r",modifiers:[.command,.shift]).disabled(controller.busy || controller.loading || controller.resolvingRepositories || selectedCount == 0)
                    .help("현재 필터에 표시된 선택 항목만 복원합니다. 이미 실행 중인 대화는 건너뜁니다. ⌘⇧R")
            }
        }.padding(20)
    }
    private func entryControls(_ profile:TerminalSessionProfile, visibleCount: Int, selectedCount: Int) -> some View {
        let windows = controller.windowChoices
        let repositories = controller.repositoryChoices
        return VStack(alignment:.leading,spacing:8) {
            HStack(spacing:10) {
                Picker("복원할 도구",selection:$controller.entryFilter.agent) {
                    ForEach(SessionProfileEntryFilter.Agent.allCases,id:\.self) {Text($0.rawValue).tag($0)}
                }.pickerStyle(.menu).labelsHidden().accessibilityLabel("복원할 도구").frame(width:110)
                Picker("저장된 창",selection:$controller.entryFilter.window) {
                    Text("모든 창").tag("")
                    ForEach(windows) {Text($0.title).tag($0.id)}
                    if !controller.entryFilter.window.isEmpty && !windows.contains(where:{$0.id == controller.entryFilter.window}) {
                        Text("선택한 창 · 현재 없음").tag(controller.entryFilter.window)
                    }
                }.labelsHidden().frame(minWidth:0,maxWidth:.infinity).accessibilityLabel("복원할 저장된 창")
                    .help("저장 시점의 창 번호입니다. 항목 수는 전체 저장 프로필 기준이며 도구·레포·검색과 함께 적용됩니다. 창 정보가 없는 기록은 별도로 표시합니다.")
            }
            HStack(spacing:8) {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("이름·레포·폴더·대화 ID 검색",text:$controller.entryFilter.query)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("복원할 세션 검색")
                if !controller.entryFilter.query.isEmpty {Button {controller.entryFilter.query=""} label:{Image(systemName:"xmark.circle.fill")}
                    .buttonStyle(.plain).accessibilityLabel("검색어 지우기")}
            }
            HStack(spacing:10) {
                Picker("레포/작업 폴더",selection:$controller.entryFilter.repository) {
                    Text("모든 레포/작업 폴더").tag("")
                    ForEach(repositories,id:\.self) {path in
                        Text((path as NSString).lastPathComponent+" · "+((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath).tag(path)
                    }
                    if !controller.entryFilter.repository.isEmpty && !repositories.contains(controller.entryFilter.repository) {
                        Text(controller.entryFilter.repository+" · 현재 없음").tag(controller.entryFilter.repository)
                    }
                }.labelsHidden().frame(minWidth:0,maxWidth:.infinity).help(controller.entryFilter.repository.isEmpty ? "같은 레포의 하위 폴더를 함께 고릅니다. Git 표식이 없으면 저장된 작업 폴더로 구분합니다.":controller.entryFilter.repository)
                    .accessibilityLabel("레포 또는 작업 폴더")
                Picker("정렬",selection:$controller.entryFilter.order) {
                    ForEach(SessionProfileEntryFilter.Order.allCases,id:\.self) {Text($0.rawValue).tag($0)}
                }.frame(width:125).help("목록의 정렬 기준입니다. 복원할 때는 저장된 창·탭 순서를 유지합니다.")
                Button {controller.entryFilter.ascending.toggle()} label: {Image(systemName:controller.entryFilter.ascending ? "arrow.up":"arrow.down")}
                    .accessibilityLabel(controller.entryFilter.ascending ? "오름차순 · 내림차순으로 변경":"내림차순 · 오름차순으로 변경")
                    .help("정렬 방향 전환")
            }
            HStack {
                Text(controller.resolvingRepositories ? "레포 확인 중…":"표시 \(visibleCount)/\(profile.entries.count)개 · 선택 \(selectedCount)개")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength:4)
                if controller.entryFilter.active {Button("필터 초기화") {controller.entryFilter = .init()}.font(.caption)}
            }
            Text("복원은 현재 표시된 선택 항목에만 적용됩니다.").font(.caption).foregroundStyle(.secondary)
        }.disabled(controller.busy || controller.loading || controller.resolvingRepositories)
    }
}

private struct ProfileDraftRow:Identifiable {
    var id:String
    var included=true
    var entry:TerminalProfileEntry
    var choices:[CodexProfileConversation]
    var detail:String?
    var captureIssue:String?
    var canQueryConversation = false
    var startsNewCLI=false
    var conversationFilter = ""
    var needsID: Bool {
        included && !startsNewCLI && UUID(uuidString: entry.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil
    }
}

private extension CodexProfileConversation {
    var pickerLabel: String {
        let name = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !name.isEmpty, name.caseInsensitiveCompare(id) != .orderedSame else { return id }
        let preview = name.count > 24 ? String(name.prefix(24)) + "…" : name
        return id + "  ·  " + preview
    }
}

struct SessionProfileConversationPicker: View {
    let choices: [CodexProfileConversation]
    @Binding var selection: String
    @Binding var query: String

    var body: some View {
        TextField("대화 제목 또는 ID로 검색", text: $query)
            .textFieldStyle(.roundedBorder).accessibilityLabel("복원할 대화 검색")
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = choices.filter { term.isEmpty || $0.id.localizedStandardContains(term) || $0.title.localizedStandardContains(term) }
        let displayed = matches.prefix(100)
        if matches.count > displayed.count {
            Text("검색 결과 \(matches.count)개 중 \(displayed.count)개 표시").font(.caption).foregroundStyle(.secondary)
        }
        if matches.isEmpty {
            Text("일치하는 대화가 없습니다.").font(.caption).foregroundStyle(.secondary)
        } else {
            Picker("복원할 대화",selection:$selection) {
                Text("이어갈 대화 선택").tag("")
                if !selection.isEmpty, !displayed.contains(where: { $0.id == selection }) {
                    Text(verbatim: selection).tag(selection)
                }
                ForEach(displayed) { choice in
                    Text(verbatim: choice.pickerLabel)
                        .accessibilityLabel(Text(verbatim: choice.id + " " + choice.title))
                        .help(Text(verbatim: choice.title))
                        .tag(choice.id)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

struct SessionProfileEditor:View {
    let draft:SessionProfileDraft
    let resolve: ((String) async throws -> TerminalProfileCandidate)?
    let save:(TerminalSessionProfile) async throws -> Void
    let cancel:()->Void
    @State private var name:String
    @State private var rows:[ProfileDraftRow]
    @State private var expandedRowID: String?
    @State private var resolving: String?
    @State private var lookupTask: Task<Void,Never>?
    @State private var saving=false
    @State private var error:String?
    @FocusState private var nameFocused:Bool
    private func setting(_ entry: Binding<TerminalProfileEntry>, _ key: WritableKeyPath<TerminalProfileExecutionSettings, String?>) -> Binding<String> {
        Binding(get: { entry.wrappedValue.executionSettings?[keyPath:key] ?? "" }, set: { text in
            var value = entry.wrappedValue.executionSettings ?? .init()
            let text = text.trimmingCharacters(in:.whitespacesAndNewlines)
            if key == \.reasoningEffort { entry.wrappedValue.usesProfileReasoningEffort = true }
            value[keyPath:key] = text.isEmpty ? nil : text
            entry.wrappedValue.executionSettings = value.isEmpty ? nil : value
        })
    }
    init(draft:SessionProfileDraft,resolve:((String) async throws -> TerminalProfileCandidate)? = nil,save:@escaping (TerminalSessionProfile) async throws -> Void,cancel:@escaping ()->Void) {
        self.draft=draft;self.resolve=resolve;self.save=save;self.cancel=cancel
        _name=State(initialValue:draft.name)
        _rows=State(initialValue:draft.candidates.map {.init(id:$0.id,included:$0.captureIssue == nil,entry:$0.entry,choices:$0.conversations,detail:$0.detail,captureIssue:$0.captureIssue,canQueryConversation:$0.canQueryConversation)})
    }
    @State private var queryGeneration = UUID()
    private func cancelQuery() {
        queryGeneration = UUID()
        lookupTask?.cancel()
        lookupTask = nil
        resolving = nil
    }
    private func query(_ id: String) {
        guard let resolve, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        cancelQuery()
        let initialSettings = rows[index].entry.executionSettings
        let capturedDirectory = draft.candidates.first { $0.id == id }?.entry.cwd
        let generation = UUID()
        queryGeneration = generation
        resolving = id
        lookupTask = Task { @MainActor in
            defer { if queryGeneration == generation { resolving = nil; lookupTask = nil } }
            do {
                let candidate = try await resolve(id)
                try Task.checkCancellation()
                guard generation == queryGeneration else { return }
                if candidate.entry.cwd != capturedDirectory {
                    if rows[index].entry.cwd == capturedDirectory { rows[index].entry.cwd = candidate.entry.cwd }
                    rows[index].choices = candidate.conversations
                    rows[index].conversationFilter = ""
                }
                rows[index].entry.conversationID = candidate.entry.conversationID
                rows[index].entry.providerHome = candidate.entry.providerHome
                if rows[index].entry.executionSettings == initialSettings {
                    rows[index].entry.executionSettings = candidate.entry.executionSettings
                }
                if !rows[index].choices.isEmpty && !rows[index].choices.contains(where: { $0.id == candidate.entry.conversationID }) {
                    rows[index].choices.append(.init(id: candidate.entry.conversationID, title: "현재 탭의 대화"))
                }
                rows[index].captureIssue = nil
                rows[index].detail = "현재 탭의 대화 ID를 확인했습니다."
            } catch {
                if !Task.isCancelled { rows[index].detail = error.localizedDescription }
            }
        }
    }
    private func finishPendingLookups() async {
        for candidate in draft.candidates where candidate.pendingConversationLookup {
            while let running = lookupTask {
                await running.value
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, !saving else { return }
            guard let row = rows.first(where: { $0.id == candidate.id }), row.included, !row.startsNewCLI,
                  row.entry.conversationID.isEmpty, row.entry.cwd == candidate.entry.cwd,
                  row.entry.host == candidate.entry.host, row.conversationFilter.isEmpty else { continue }
            query(row.id)
            await lookupTask?.value
        }
    }

    private var profile:TerminalSessionProfile {get throws {
        let included=rows.filter(\.included)
        return try TerminalSessionProfile(id:draft.profileID,name:name,entries:included.map(\.entry))
            .validatedForSaving(newCLIIDs:Set(included.filter(\.startsNewCLI).map { $0.entry.id }))
    }}
    private var validationError:String? {
        do {_ = try profile;return nil} catch {return error.localizedDescription}
    }
    private func sessionHeader(_ row: Binding<ProfileDraftRow>) -> some View {
        let item = row.wrappedValue
        let entry = item.entry
        let title = entry.title.isEmpty ? entry.agentTitle : entry.title
        let expanded = expandedRowID == item.id
        let needsID = item.needsID
        return HStack(spacing: 10) {
            Toggle("저장에 포함", isOn: row.included)
                .toggleStyle(.checkbox).labelsHidden()
                .accessibilityLabel("\(title) 저장에 포함")
            Button {
                expandedRowID = expanded ? nil : item.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).frame(width: 12)
                    Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if resolving == item.id {
                        ProgressView().controlSize(.small)
                    } else if item.captureIssue != nil || needsID {
                        Label(item.captureIssue == nil ? "ID 확인" : "캡처 확인", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange).fixedSize()
                    } else if item.startsNewCLI {
                        Text("새 CLI").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(entry.agentTitle).font(.caption).foregroundStyle(.secondary)
                    if entry.host == .terminal, let tab = entry.terminalTab {
                        Text("창 \(tab.windowOrder + 1) · 탭 \(tab.tabOrder + 1)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title) 세부 설정")
            .accessibilityValue([expanded ? "펼침" : "접힘", entry.agentTitle, entry.terminalTabSummary,
                                 item.captureIssue ?? (needsID ? "대화 ID 확인 필요" : "")].filter { !$0.isEmpty }.joined(separator: ", "))
            .help([title, item.captureIssue ?? entry.conversationID].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        .frame(minHeight: 30)
    }

    @ViewBuilder private func sessionDetails(_ binding: Binding<ProfileDraftRow>) -> some View {
        let row = binding.wrappedValue
        if let issue = row.captureIssue {
            Label(issue, systemImage:"exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
        }
        if row.included || row.captureIssue == nil {
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Text(row.entry.agentTitle).font(.callout)
                    Spacer(minLength:8)
                    Picker("복원 앱",selection:binding.entry.host) {
                        Text("Terminal").tag(TerminalProfileEntry.Host.terminal)
                        Text("iTerm2").tag(TerminalProfileEntry.Host.iterm)
                    }.frame(width:180)
                }
                if !row.entry.terminalTabSummary.isEmpty {
                    Text(row.entry.terminalTabSummary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                TextField("작업 폴더",text:binding.entry.cwd).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(row.entry.title) 작업 폴더").help("이 대화를 다시 열 작업 폴더의 전체 경로")
                if let home=row.entry.providerHome {Text("CLI 설정 폴더: "+home).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)}
                TextField("모델 · 비워 두면 CLI 설정 유지",text:setting(binding.entry, \.model)).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(row.entry.title) 복원 모델")
                HStack {
                    Picker("추론 수준",selection:setting(binding.entry, \.reasoningEffort)) {
                        Text("CLI 설정 유지").tag("")
                        ForEach(row.entry.agent == "codex" ? ["none","minimal","low","medium","high","xhigh","max","ultra"] : ["low","medium","high","xhigh","max"],id:\.self) { Text($0).tag($0) }
                    }
                    if row.entry.agent == "codex" {
                        Picker("처리 속도",selection:setting(binding.entry, \.serviceTier)) {
                            Text("CLI 설정 유지").tag("")
                            Text("Standard").tag("default")
                            Text("Fast").tag("priority")
                            Text("Ultrafast").tag("ultrafast")
                            Text("Flex").tag("flex")
                        }
                    }
                }
                Text("확인한 실행 설정을 저장합니다. 비어 있는 항목은 CLI 설정을 유지합니다. 처리 속도는 모델·계정의 지원 범위에 따라 적용됩니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Picker("복원 방식",selection:binding.startsNewCLI) {
                    Text("대화 이어가기").tag(false)
                    Text("새 CLI 실행").tag(true)
                }.accessibilityLabel("\(row.entry.title) 복원 방식")
                if row.startsNewCLI {
                    Text("저장한 폴더에서 새 CLI를 엽니다. 이전 대화는 복원하지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                } else {
                    if !row.choices.isEmpty {
                        SessionProfileConversationPicker(choices: row.choices, selection: binding.entry.conversationID,
                                                         query: binding.conversationFilter)
                    }
                    TextField("대화 ID",text:binding.entry.conversationID).textFieldStyle(.roundedBorder)
                        .font(.system(.callout,design:.monospaced)).accessibilityLabel("\(row.entry.title) 대화 ID")
                        .help("자동 확인한 대화를 저장하거나 이어갈 대화의 UUID를 입력하세요.")
                    if UUID(uuidString: row.entry.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
                        HStack {
                            Label {Text("이어갈 대화를 확인해주세요").foregroundStyle(.primary)}
                                icon: {Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)}
                                .font(.caption)
                            if draft.capturesLiveSessions, row.canQueryConversation, resolve != nil {
                                if resolving == row.id {
                                    ProgressView().controlSize(.small); Text("조회 중…").font(.caption)
                                }
                                else {
                                    Button("이 탭의 대화 ID 조회") { query(row.id) }
                                        .controlSize(.small).disabled(saving)
                                        .help("현재 탭과 로컬 대화 기록에서 대화 ID를 확인합니다.")
                                }
                            }
                        }
                    }
                    if let detail=row.detail {Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
                }
            }.padding(.leading,20).disabled(!row.included || resolving == row.id)
            if resolving == row.id { Button("조회 중단", action: cancelQuery).controlSize(.small).padding(.leading,20) }
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text("세션 프로필 저장").font(.title2.weight(.semibold))
            Text(draft.requestedLayout && rows.contains { $0.included && $0.entry.host == .terminal && $0.entry.terminalTab == nil }
                 ? "위치를 모르는 탭은 기본 배치로 복원합니다." : "저장할 세션을 선택하세요.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Text("프로필 이름")
                TextField("예: 업무 개발, 개인 프로젝트",text:$name).textFieldStyle(.roundedBorder).focused($nameFocused)
                    .accessibilityLabel("프로필 이름").help("이름이 다른 프로필을 여러 개 저장할 수 있습니다. 최대 80자")
            }
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach($rows) { $row in
                        VStack(alignment:.leading,spacing:0) {
                            sessionHeader($row)
                            if expandedRowID == row.id {
                                VStack(alignment:.leading,spacing:8) {
                                    sessionDetails($row)
                                }.padding(.vertical,8)
                            }
                            Divider()
                        }
                    }
                }.padding(.trailing,8)
            }
            if let message=error ?? (name.isEmpty ? nil:validationError) {
                Label(message,systemImage:"exclamationmark.circle").font(.callout).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true)
            }
            HStack(spacing:10) {
                Text("대화 \(rows.filter {$0.included && !$0.startsNewCLI && !$0.needsID}.count)개 · 새 CLI \(rows.filter {$0.included && $0.startsNewCLI}.count)개").font(.caption).foregroundStyle(.secondary)
                if rows.contains(where: \.needsID), rows.contains(where: { $0.included && !$0.needsID }) {
                    Button("ID 미확인 항목 제외") {
                        for index in rows.indices where rows[index].needsID { rows[index].included = false }
                    }.controlSize(.small).disabled(saving || resolving != nil)
                }
                if saving {ProgressView().controlSize(.small)}
                Spacer()
                Button("취소",action:cancel).keyboardShortcut(.cancelAction).disabled(saving)
                Button("프로필 저장") {
                    cancelQuery();saving=true;error=nil
                    Task {do {try await save(profile)} catch {self.error=error.localizedDescription};saving=false}
                }.keyboardShortcut(.defaultAction).disabled(saving || validationError != nil)
            }
        }.padding(24).frame(width:700,height:620).onAppear {nameFocused=true}.task(id: draft.id) { await finishPendingLookups() }.onDisappear {cancelQuery()}
    }
}
