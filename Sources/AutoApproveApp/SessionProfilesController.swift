import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AutoApproveCore
import os

extension TerminalProfileEntry {
    var agentTitle: String { AgentKind(rawValue: agent)?.title ?? agent }
}

struct SessionProfileDraft: Identifiable {
    let id=UUID()
    var profileID: UUID
    var name: String
    var candidates: [TerminalProfileCandidate]
    var groups:[TerminalProfileGroup]=[]
    var baseline: TerminalSessionProfile?
    var capturesLiveSessions=false
    var requestedLayout=false
}

struct SessionProfileEntryFilter:Equatable {
    enum Agent:String,CaseIterable {case all="전체",codex="Codex",claude="Claude",agy="Antigravity"}
    enum Order:String,CaseIterable {case saved="저장 순서",window="창·탭",repository="레포",agent="도구",title="이름"}
    struct WindowChoice:Identifiable,Equatable {let id:String;let title:String}
    var agent:Agent = .all
    var window=""
    var repository=""
    var query=""
    var order:Order = .saved
    var ascending=true
    var active:Bool {agent != .all || !window.isEmpty || !repository.isEmpty || !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}
    static func windowKey(_ entry:TerminalProfileEntry) -> String {
        guard entry.host == .terminal else {return "iterm:unknown"}
        return "terminal:"+(entry.terminalTab?.window.uuidString ?? "unknown")
    }
    static func windowName(_ entry:TerminalProfileEntry) -> String {
        guard entry.host == .terminal else {return "iTerm2 · 창 정보 없음"}
        return entry.terminalTab.map {"Terminal 창 \($0.windowOrder+1)"} ?? "Terminal · 창 정보 없음"
    }
    static func windowPosition(_ entry:TerminalProfileEntry) -> String {
        entry.host == .terminal ? entry.terminalTab.map {"창 \($0.windowOrder+1) · 탭 \($0.tabOrder+1)"} ?? "창 정보 없음":"창 정보 없음"
    }
    private static func windowOrder(_ entry:TerminalProfileEntry,_ offset:Int) -> (Int,Int,Int) {
        (entry.host == .terminal ? 0:1,entry.host == .terminal ? entry.terminalTab?.windowOrder ?? 512:512,entry.host == .terminal ? entry.terminalTab?.tabOrder ?? offset:offset)
    }
    static func windows(for entries:[TerminalProfileEntry]) -> [WindowChoice] {
        let groups=Dictionary(grouping:entries,by:windowKey)
        return groups.sorted {left,right in windowOrder(left.value[0],0)<windowOrder(right.value[0],0)}
            .map {WindowChoice(id:$0.key,title:windowName($0.value[0])+" · \($0.value.count)개")}
    }
    func entries(_ entries:[TerminalProfileEntry],repositories:[String:String]) -> [TerminalProfileEntry] {
        let query=query.trimmingCharacters(in:.whitespacesAndNewlines)
        return entries.enumerated().filter {_,entry in
            (agent == .all || entry.agent == (agent == .agy ? "agy":agent == .codex ? "codex":"claude")) &&
            (window.isEmpty || Self.windowKey(entry) == window) &&
            (repository.isEmpty || (repositories[entry.cwd] ?? entry.cwd) == repository) &&
            (query.isEmpty || [entry.title,entry.cwd,entry.conversationID,repositories[entry.cwd] ?? entry.cwd]
                .contains { $0.localizedStandardContains(query) })
        }.sorted {left,right in
            let comparison:ComparisonResult
            switch order {
            case .saved:return ascending ? left.offset<right.offset:left.offset>right.offset
            case .window:
                let a=Self.windowOrder(left.element,left.offset),b=Self.windowOrder(right.element,right.offset)
                return a == b ? left.offset<right.offset:(ascending ? a<b:a>b)
            case .repository:comparison=(repositories[left.element.cwd] ?? left.element.cwd).localizedStandardCompare(repositories[right.element.cwd] ?? right.element.cwd)
            case .agent:comparison=left.element.agent.localizedStandardCompare(right.element.agent)
            case .title:comparison=left.element.title.localizedStandardCompare(right.element.title)
            }
            if comparison == .orderedSame {return left.offset<right.offset}
            return comparison == (ascending ? .orderedAscending:.orderedDescending)
        }.map(\.element)
    }
    // Read markers only, off the main actor. No Git subprocess, config, or CLI
    // conversation lookup. Missing repositories remain exact working folders.
    static func repositories(for paths:[String]) -> [String:String] {
        let manager=FileManager.default;var roots:[String:String]=[:],missing=Set<String>(),result:[String:String]=[:]
        for path in Set(paths) {
            var directory=URL(fileURLWithPath:path).standardizedFileURL,visited:[String]=[],root:String?
            for _ in 0..<128 {
                let current=directory.path
                if let cached=roots[current] {root=cached;break}
                if missing.contains(current) {break}
                visited.append(current)
                if manager.fileExists(atPath:directory.appendingPathComponent(".git").path) {root=current;break}
                if current == "/" {break};directory.deleteLastPathComponent()
            }
            if let root {for item in visited {roots[item]=root}}
            else {missing.formUnion(visited)}
            result[path]=root ?? path
        }
        return result
    }
}

@MainActor final class SessionProfilesController: ObservableObject {
    let store: TerminalProfileStore
    @Published private(set) var profiles:[TerminalSessionProfile]=[]
    @Published private(set) var autosaveProfileID: UUID?
    var profileDirectory: String { store.directory.standardizedFileURL.path }

    func selectAutosaveProfile(_ id: UUID?) {
        do { try store.selectAutosaveProfile(id); autosaveProfileID = id }
        catch { self.error = error.localizedDescription }
    }
    @Published var selectedID:UUID? {didSet {if oldValue != selectedID {message=nil;results=[:];prepareEntries(reset:true)}}}
    @Published var entryFilter=SessionProfileEntryFilter()
    @Published var selectedEntries=Set<UUID>()
    @Published private(set) var repositories:[String:String]=[:]
    @Published private(set) var resolvingRepositories=false
    @Published var draft:SessionProfileDraft?
    @Published private(set) var busy=false
    @Published private(set) var loading=false
    @Published var error:String?
    @Published private(set) var message:String?
    @Published private(set) var results:[UUID:TerminalProfileRestoreResult]=[:]
    private let captureForSaving:@MainActor (Bool, [TerminalProfileEntry]) async throws -> [TerminalProfileCandidate]
    private let queryConversation: (@MainActor (TerminalProfileCandidate) async throws -> TerminalProfileCandidate)?
    private let activeSessions:@MainActor () async throws -> [TerminalProfileCandidate]
    private let captureGroups:@MainActor ([TerminalProfileCandidate]) throws -> [TerminalProfileGroup]
    private let restoreGroups:@MainActor (TerminalSessionProfile,[TerminalProfileRestoreResult],[TerminalProfileCandidate]) async throws -> Void
    private let launch:(@Sendable (TerminalProfileEntry,String?) async throws -> String)?
    private let selectTab:@Sendable (String,String) async throws -> Void
    private let restorer=TerminalProfileRestorer()
    @Published private(set) var restoreTask: Task<Void, Never>?
    private var savingProfileID: UUID?
    private var repositoryTask:Task<Void,Never>?
    private var repositoryGeneration=UUID()
    init(store:TerminalProfileStore,capture:@escaping @MainActor () async throws -> [TerminalProfileCandidate],
         activeSessions:(@MainActor () async throws -> [TerminalProfileCandidate])? = nil,
         captureForSaving:(@MainActor (Bool, [TerminalProfileEntry]) async throws -> [TerminalProfileCandidate])? = nil,
         queryConversation:(@MainActor (TerminalProfileCandidate) async throws -> TerminalProfileCandidate)? = nil,
         captureGroups:@escaping @MainActor ([TerminalProfileCandidate]) throws -> [TerminalProfileGroup] = {_ in []},
         restoreGroups:@escaping @MainActor (TerminalSessionProfile,[TerminalProfileRestoreResult],[TerminalProfileCandidate]) async throws -> Void = {_,_,_ in},
         launch:(@Sendable (TerminalProfileEntry,String?) async throws -> String)? = nil,
         selectTab:(@Sendable (String,String) async throws -> Void)? = nil) {
        self.store=store;self.activeSessions=activeSessions ?? capture
        self.captureForSaving=captureForSaving ?? { _,_ in try await capture() }
        self.queryConversation=queryConversation
        self.captureGroups=captureGroups;self.restoreGroups=restoreGroups
        self.launch=launch
        if let selectTab {self.selectTab=selectTab}
        else if launch == nil {self.selectTab={try await TerminalProfileLauncher.selectTab($0,afterOpening:$1)}}
        else {self.selectTab={_,_ in}}
    }
    convenience init(engine:ApprovalEngine) {
        self.init(store:TerminalProfileStore(directory:engine.paths.directory.appendingPathComponent("session-profiles",isDirectory:true)),
                  capture:{try await engine.terminalProfileCandidates(includeLayout:false)},
                  captureForSaving:{try await engine.terminalProfileSaveCandidates(readWindowLayout:$0,savedEntries:$1)},
                  queryConversation:engine.resolveProfileConversation,
                  captureGroups:{try engine.terminalProfileGroups(candidates:$0)},
                  restoreGroups:{try await engine.restoreTerminalProfileGroups($0,results:$1,previous:$2)})
    }
    @Published private var selectedPreview: TerminalSessionProfile?
    var selected:TerminalSessionProfile? { selectedPreview ?? profiles.first { $0.id == selectedID } }
    private func editingBaseline(_ profile: TerminalSessionProfile) -> TerminalSessionProfile {
        if profile == selectedPreview, let stored = profiles.first(where: { $0.id == profile.id }) { return stored }
        return profile
    }
    var visibleEntries:[TerminalProfileEntry] {entryFilter.entries(selected?.entries ?? [],repositories:repositories)}
    var selectedVisibleIDs:Set<UUID> {selectedEntries.intersection(visibleEntries.map(\.id))}
    var windowChoices:[SessionProfileEntryFilter.WindowChoice] {SessionProfileEntryFilter.windows(for:selected?.entries ?? [])}
    var repositoryChoices:[String] {Array(Set((selected?.entries ?? []).map {repositories[$0.cwd] ?? $0.cwd})).sorted {$0.localizedStandardCompare($1) == .orderedAscending}}
    var canRestoreSelection:Bool {!busy && !loading && !resolvingRepositories && !selectedVisibleIDs.isEmpty}
    func selectVisible(_ included:Bool) {
        let ids=Set(visibleEntries.map(\.id))
        if included {selectedEntries.formUnion(ids)} else {selectedEntries.subtract(ids)}
    }
    func restoreSelection() async {
        guard canRestoreSelection,let profile=selected else {return}
        // Capture the visible intersection before the first await. Hidden checked
        // rows and display sorting never widen or reorder the restore plan.
        let ids=selectedVisibleIDs
        await restore(profile,selected:ids)
    }
    func waitForRepositories() async {await repositoryTask?.value}
    private func prepareEntries(reset:Bool) {
        repositoryTask?.cancel();let generation=UUID();repositoryGeneration=generation
        selectedPreview = nil
        guard let profile=selected else {selectedEntries=[];repositories=[:];resolvingRepositories=false;return}
        if reset {entryFilter = .init();selectedEntries=Set(profile.entries.map(\.id))}
        else {selectedEntries.formIntersection(profile.entries.map(\.id))}
        resolvingRepositories=true
        let entries = profile.entries
        let refreshSettings = profile.id != savingProfileID
        repositoryTask=Task { [weak self] in
            let (value, refreshed) = await Task.detached(priority:.utility) {
                (SessionProfileEntryFilter.repositories(for:entries.map(\.cwd)), refreshSettings ? TerminalProfileExecutionSettingsReader.refreshed(entries) : entries)
            }.value
            guard let self,self.repositoryGeneration==generation,self.selectedID==profile.id else {return}
            if refreshed != entries {
                var preview = profile
                preview.entries = refreshed
                self.selectedPreview = preview
            }
            self.repositories=value;self.resolvingRepositories=false
        }
    }
    private var pendingReload = false
    func reload() async {
        guard !loading else { pendingReload = true; return }
        loading=true
        defer {
            loading=false
            if pendingReload { pendingReload=false; Task { await self.reload() } }
        }
        let store=store
        do {
            let listing=try await Task.detached(priority:.utility) {try store.list()}.value
            let previousID=selectedID,previousEntries=selected?.entries.map(\.id)
            profiles=listing.profiles
            autosaveProfileID = try store.autosaveProfileID()
            if !profiles.contains(where:{$0.id == selectedID}) {selectedID=profiles.first?.id}
            if previousID==selectedID {prepareEntries(reset:previousEntries != profiles.first(where: { $0.id == selectedID })?.entries.map(\.id))}
            await waitForRepositories()
            if !listing.warnings.isEmpty {error="읽지 못한 프로필 \(listing.warnings.count)개가 있습니다. 파일을 확인한 뒤 다시 불러와주세요.\n"+listing.warnings.prefix(3).joined(separator:"\n")}
        } catch {self.error=error.localizedDescription}
    }
    func captureCurrent(replacing:TerminalSessionProfile? = nil, readWindowLayout:Bool = false) async {
        guard !busy else {return};busy=true;error=nil;message=nil;defer {busy=false}
        do {
            let baseline = replacing.map(editingBaseline)
            let previousEntries = replacing?.entries ?? []
            let candidates=try await captureForSaving(readWindowLayout,previousEntries)
            guard !candidates.isEmpty else {throw AppError.message("실행 중인 에이전트 세션이 없습니다. 터미널에서 CLI를 연 뒤 다시 저장해주세요.")}
            var snapshot=SessionProfileDraft(profileID:replacing?.id ?? UUID(),name:replacing?.name ?? "",candidates:candidates,
                groups:try captureGroups(candidates),baseline:baseline,capturesLiveSessions:true,requestedLayout:readWindowLayout)
            if !previousEntries.isEmpty {
                let occupied = Set(candidates.compactMap { $0.entry.terminalTab?.windowOrder })
                for index in snapshot.candidates.indices {
                    let entry = snapshot.candidates[index].entry
                    guard entry.host == .terminal, entry.resumesConversation, entry.terminalTab == nil else { continue }
                    let saved = previousEntries.first {
                        $0.host == .terminal && $0.key == entry.key
                    }?.terminalTab
                    // Do not mix an old window with a newly captured one at the same position.
                    if let saved, !readWindowLayout || !occupied.contains(saved.windowOrder) {
                        snapshot.candidates[index].entry.terminalTab = saved
                    }
                }
            }
            draft=snapshot
        } catch {self.error=error.localizedDescription}
    }
    func resolveConversation(draftID: UUID, rowID: String) async throws -> TerminalProfileCandidate {
        guard let draft, draft.id == draftID, draft.capturesLiveSessions,
              let index = draft.candidates.firstIndex(where: { $0.id == rowID }),
              draft.candidates[index].canQueryConversation, let queryConversation else {
            throw AppError.message("현재 프로필에서 조회할 탭을 다시 선택해주세요.")
        }
        let candidate = try await queryConversation(draft.candidates[index])
        try Task.checkCancellation()
        guard self.draft?.id == draftID, candidate.id == rowID, candidate.entry.id == draft.candidates[index].entry.id,
              candidate.entry.resumesConversation else { throw AppError.message("조회 중 선택한 세션이 바뀌었습니다.") }
        self.draft?.candidates[index] = candidate
        return candidate
    }
    func edit(_ profile:TerminalSessionProfile) {
        let baseline = editingBaseline(profile)
        let candidates = profile.entries.map { displayed in
            var entry = displayed
            if entry.executionSettings?.reasoningEffort == nil,
               let effort = baseline.entries.first(where: { $0.id == entry.id })?.executionSettings?.reasoningEffort {
                var settings = entry.executionSettings ?? .init()
                settings.reasoningEffort = effort
                entry.executionSettings = settings
            }
            return TerminalProfileCandidate(id: entry.id.uuidString, entry: entry)
        }
        do {draft = .init(profileID:profile.id,name:profile.name,candidates:candidates,groups:try profile.groups ?? captureGroups(candidates),baseline:baseline)}
        catch {self.error=error.localizedDescription}
    }
    func save(_ profile:TerminalSessionProfile) async throws {
        guard !busy else {throw AppError.message("다른 프로필 작업을 마친 뒤 저장해주세요.")}
        busy=true;savingProfileID=profile.id
        defer {busy=false;savingProfileID=nil}
        let store=store
        var value=profile
        if let draft,draft.profileID==profile.id {
            for index in value.entries.indices {
                let chosen = value.entries[index]
                if let baseline = draft.candidates.first(where: { $0.entry.id == chosen.id }),
                   chosen.executionSettings?.reasoningEffort != baseline.entry.executionSettings?.reasoningEffort {
                    value.entries[index].usesProfileReasoningEffort = true
                }
            }
            value.groups=TerminalProfileGroup.selecting(draft.groups,entries:value.entries)
        }
        value.schema=4
        let saved=value, baseline = draft?.profileID == profile.id ? draft?.baseline : nil
        let openedEntries = draft?.candidates.map(\.entry)
        let committed = try await Task.detached(priority:.utility) {
            try store.save(saved, expected: baseline, openedEntries: openedEntries)
        }.value
        let conversations=committed.entries.filter(\.resumesConversation).count
        selectedID=profile.id;draft=nil;message="‘\(profile.name)’ 저장 완료 · 대화 \(conversations)개 · 새 CLI \(committed.entries.count-conversations)개";error=nil
        await reload()
    }
    func cancelRestore() {
        guard let restoreTask, !restoreTask.isCancelled else { return }
        restoreTask.cancel()
        message = "복원을 중단하고 있습니다…"
    }

    func restore(_ profile:TerminalSessionProfile,selected:Set<UUID>) async {
        guard !busy else {return}
        busy=true;error=nil;message="실행 중인 세션을 확인하고 있습니다…";results=[:]
        let task = Task { await performRestore(profile, selected: selected) }
        restoreTask = task
        defer { restoreTask = nil; busy = false }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func performRestore(_ profile:TerminalSessionProfile,selected:Set<UUID>) async {
        do {
            try Task.checkCancellation()
            let candidates=try await activeSessions(),active=candidates.map(\.entry)
            try Task.checkCancellation()
            let anchors=Dictionary(candidates.compactMap {candidate in candidate.entry.host == .terminal ? candidate.tty.map {(candidate.entry.key,$0)}:nil},uniquingKeysWith:{first,_ in first})
            let store = self.store
            let replacements = OSAllocatedUnfairLock(initialState: [UUID: TerminalProfileEntry]())
            let dispatch: @Sendable (TerminalProfileEntry, String?) async throws -> String = launch ?? { entry, anchor in
                try await TerminalProfileLauncher.launch(entry, anchorTTY: anchor, recoverMissing: { missing in
                    let recovered = try store.recoverMissingCodexConversation(missing, profileID: profile.id, allowNewConversation: true)
                    if recovered.conversationID != missing.conversationID {
                        replacements.withLock { $0[missing.id] = recovered }
                    }
                    return recovered
                })
            }
            let prepare: (@Sendable (TerminalProfileEntry, String?) async throws -> String)?
            if launch == nil {
                prepare = { entry, anchor in try await TerminalProfileLauncher.prepareTerminal(entry, anchor: anchor) }
            } else { prepare = nil }
            let values=try await restorer.restore(profile,selected:selected,active:active,activeTerminalTTYs:anchors,
                prepareTerminal: prepare, launch:dispatch,selectTab:selectTab) { [weak self] result in
                self?.results[result.id]=result
                if self?.restoreTask?.isCancelled != true { self?.message="\(self?.results.count ?? 0)/\(selected.count)개 처리" }
            }
            try Task.checkCancellation()
            let labels: [(TerminalProfileRestoreResult.Phase,String)] = [
                (.opened,"실행 확인"), (.alreadyOpen,"이미 열림"), (.needsReview,"확인 필요"), (.failed,"실패")
            ]
            message = labels.compactMap { phase, label in
                let count = values.filter { $0.phase == phase }.count
                return count > 0 ? "\(label) \(count)개" : nil
            }.joined(separator:" · ")
            var restored = profile
            let updated = replacements.withLock { $0 }
            if !updated.isEmpty {
                restored.entries = restored.entries.map { updated[$0.id] ?? $0 }
                if let groups = restored.groups { restored.groups = TerminalProfileGroup.selecting(groups, entries: restored.entries) }
                for id in updated.keys where results[id]?.phase == .opened {
                    results[id]?.detail = "복원 기록이 없어 같은 설정으로 새 Codex 세션을 열었습니다."
                }
                await reload()
            }
            try await restoreGroups(restored,values,candidates)
        } catch {
            if Task.isCancelled {
                message = "복원을 중단했습니다. 실행 확인 \(results.values.filter { $0.phase == .opened }.count)개"
            } else {
                self.error=error.localizedDescription
                if results.isEmpty { message=nil }
            }
        }
    }
    func importProfile() {
        guard !busy else {return}
        let panel=NSOpenPanel();panel.allowedContentTypes=[.json];panel.allowsMultipleSelection=false;panel.canChooseDirectories=false;panel.message="저장한 AutoApprove 세션 프로필을 선택하세요."
        panel.begin { [weak self] response in
            guard response == .OK,let source=panel.url else {return}
            Task { @MainActor [weak self] in
                guard let self,!self.busy else {return};self.busy=true;defer {self.busy=false};let store=self.store
                do {let value=try await Task.detached(priority:.utility) {try store.importFile(source)}.value;self.selectedID=value.id;self.error=nil;self.message="프로필을 가져왔습니다. 저장된 세션을 확인한 뒤 복원하세요.";await self.reload()}
                catch {self.error=error.localizedDescription}
            }
        }
    }
    func export(_ profile:TerminalSessionProfile) {
        let panel=NSSavePanel();panel.allowedContentTypes=[.json]
        let name=profile.name.replacingOccurrences(of:"/",with:"-").replacingOccurrences(of:":",with:"-")
        var filename=""
        for character in name {guard filename.utf8.count+String(character).utf8.count<=160 else {break};filename.append(character)}
        panel.nameFieldStringValue=(filename.isEmpty ? "세션 프로필":filename)+".autoapprove-profile.json";panel.message="프로필 파일에는 작업 폴더와 대화 ID가 포함됩니다."
        panel.begin { [weak self] response in
            guard response == .OK,let target=panel.url else {return}
            Task { @MainActor [weak self] in
                guard let self,!self.busy else {return};self.busy=true;defer {self.busy=false}
                do {try await Task.detached(priority:.utility) {try TerminalProfileStore.write(TerminalProfileStore.encode(profile),to:target)}.value;self.error=nil;self.message="프로필 파일을 내보냈습니다."}
                catch {self.error=error.localizedDescription}
            }
        }
    }
    func trash(_ profile:TerminalSessionProfile) async {
        guard !busy else {return};busy=true;defer {busy=false};let store = store
        do {try await Task.detached(priority:.utility) {try store.trashProfile(profile.id)}.value;error=nil;message="프로필을 휴지통으로 옮겼습니다.";await reload()}
        catch {self.error=error.localizedDescription}
    }
    func reveal(_ profile:TerminalSessionProfile) {NSWorkspace.shared.activateFileViewerSelecting([store.file(profile.id)])}
    func openFolder() async {
        let store=store
        do {try await Task.detached(priority:.utility) {try store.prepare()}.value;NSWorkspace.shared.open(store.directory)}
        catch {self.error=error.localizedDescription}
    }
}
