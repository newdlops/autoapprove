import SwiftUI
import AppKit
import AutoApproveCore

@main struct SessionProfilesRender {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let root=URL(fileURLWithPath:CommandLine.arguments[1])
        let store=TerminalProfileStore(directory:root.appendingPathComponent("render-data"))
        var entries:[TerminalProfileEntry]=[]
        for i in 0..<24 {
            let agent=i==1 ? "agy" : i%2==0 ? "codex":"claude"
            let conversation=i<2 ? "":String(format:"00000000-0000-4000-8000-%012d",i+1)
            var entry=TerminalProfileEntry(title:"긴 프로젝트 작업 \(i+1) · Codex와 Claude 대화 복원",agent:agent,cwd:"/fixture/여러 프로젝트/긴 작업 폴더 이름/프로젝트-\(i)",conversationID:conversation)
            if i==0 {entry.providerHome="/fixture/CLI 설정을 따로 보관하는 긴 폴더 이름/.codex"}
            entry.terminalTab = .init(window:UUID(uuidString:String(format:"10000000-0000-4000-8000-%012d",i/8+1))!,windowOrder:i/8,tabOrder:i%8,selected:i%8==0,settingsName:i==0 ? "사용자 지정 긴 Terminal 설정 프로필 이름":"Pro")
            entries.append(entry)
            entries[entries.count-1].executionSettings = i == 1 ? nil : .init(model:i%2==0 ? "gpt-6.1-sol":"claude-opus-5-5",reasoningEffort:i%2==0 ? "xhigh":"max",serviceTier:i%2==0 ? (i%4==0 ? "ultrafast":"priority"):nil)
        }
        let profile=try store.save(.init(name:"여러 창 작업 프로필 · 재부팅 뒤 이어가기",entries:entries))
        let controller=SessionProfilesController(store:store,capture:{[]},launch:{_,_ in "/dev/fixture-render"})
        await controller.reload();controller.selectedID=profile.id;await controller.waitForRepositories()
        controller.selectAutosaveProfile(profile.id)
        try await render(SessionProfilesWindow(controller:controller),name:"autosave-selected-minimum",width:700,height:480,scheme:.light,root:root)
        controller.selectAutosaveProfile(nil)
        let failureStore=TerminalProfileStore(directory:root.appendingPathComponent("failure-data"))
        let failureEntry=TerminalProfileEntry(title:"복원할 대화",agent:"codex",cwd:"/tmp",conversationID:"00000000-0000-4000-8000-000000000001")
        let failureProfile=try failureStore.save(.init(name:"복원 확인",entries:[failureEntry]))
        let failure=SessionProfilesController(store:failureStore,capture:{[]},launch:{_,_ in throw RemoteHTTPError(409,"새 Terminal 탭의 화면 반영을 확인하지 못했습니다.",diagnostics:["command_delivery":"not_started","tab_creation":"unknown"])})
        await failure.reload();failure.selectedID=failureProfile.id;await failure.waitForRepositories()
        await failure.restore(failureProfile,selected:[failureEntry.id])
        let pending = SessionProfilesController(store:failureStore,capture:{[]},activeSessions:{
            try await Task.sleep(for:.seconds(20));return []
        },launch:{_,_ in throw AppError.message("Cancelled fixture dispatched")})
        await pending.reload();pending.selectedID=failureProfile.id;await pending.waitForRepositories()
        let restore = Task { await pending.restore(failureProfile,selected:[failureEntry.id]) }
        while pending.restoreTask == nil { await Task.yield() }
        try await render(SessionProfilesWindow(controller:pending),name:"cancel-minimum",width:700,height:480,scheme:.light,root:root)
        pending.cancelRestore()
        await restore.value
        try await render(SessionProfilesWindow(controller:pending),name:"cancelled-default",width:860,height:640,scheme:.dark,root:root)
        for (name,width,height) in [("failure-minimum",700,480),("failure-default",860,640),("failure-wide",1100,800)] {
            for (theme,scheme) in [("light",ColorScheme.light),("dark",ColorScheme.dark)] {
                try await render(SessionProfilesWindow(controller:failure),name:name+"-"+theme,width:width,height:height,scheme:scheme,root:root)
            }
        }
        for (name,width,height) in [("minimum",700,480),("default",860,640),("wide",1100,800)] {
            for (theme,scheme) in [("light",ColorScheme.light),("dark",ColorScheme.dark)] {
                try await render(SessionProfilesWindow(controller:controller),name:name+"-"+theme,width:width,height:height,scheme:scheme,root:root)
            }
        }
        controller.entryFilter.window=SessionProfileEntryFilter.windowKey(entries[8]);controller.entryFilter.order = .window
        for scheme in [ColorScheme.light,.dark] {
            try await render(SessionProfilesWindow(controller:controller),name:scheme == .dark ? "window-filter-dark":"window-filter-light",width:700,height:480,scheme:scheme,root:root)
        }
        controller.entryFilter.agent = .codex
        try await render(SessionProfilesWindow(controller:controller),name:"codex-filter-light",width:700,height:480,scheme:.light,root:root)
        controller.entryFilter.query="검색 결과가 없는 작업"
        try await render(SessionProfilesWindow(controller:controller),name:"filtered-empty-dark",width:700,height:480,scheme:.dark,root:root)
        controller.entryFilter = .init();controller.selectedEntries=[]
        try await render(SessionProfilesWindow(controller:controller),name:"none-selected-light",width:860,height:640,scheme:.light,root:root)
        controller.selectVisible(true)
        var legacy=TerminalSessionProfile(name:"기존 작업 프로필 · 창 정보가 없는 이전 프로필",entries:Array(entries.prefix(2)).map {value in var entry=value;entry.terminalTab=nil;entry.executionSettings=nil;return entry})
        legacy.schema=1;_ = try store.save(legacy);await controller.reload();controller.selectedID=legacy.id;await controller.waitForRepositories()
        try await render(SessionProfilesWindow(controller:controller),name:"legacy-light",width:700,height:480,scheme:.light,root:root)
        controller.selectedID=profile.id;await controller.waitForRepositories()
        controller.error="프로필 파일을 읽지 못했습니다. 파일 형식을 확인한 뒤 다시 불러와주세요. "+String(repeating:"긴 오류 안내. ",count:16)
        try await render(SessionProfilesWindow(controller:controller),name:"error-light",width:700,height:480,scheme:.light,root:root)
        for (name,error) in [("access-denied",TerminalProfileAccessError.accessibilityDenied),("terminal-closed",.terminalNotRunning)] {
            controller.error=error.localizedDescription
            for scheme in [ColorScheme.light,.dark] {
                try await render(SessionProfilesWindow(controller:controller),name:name+(scheme == .dark ? "-dark":"-light"),width:700,height:480,scheme:scheme,root:root)
            }
        }
        let empty=SessionProfilesController(store:.init(directory:root.appendingPathComponent("empty-data")),capture:{[]},launch:{_,_ in "/dev/fixture-render"})
        await empty.reload()
        try await render(SessionProfilesWindow(controller:empty),name:"empty-light",width:700,height:480,scheme:.light,root:root)
        var missing=entries[1];missing.conversationID=""
        let draft=SessionProfileDraft(profileID:UUID(),name:"대화 확인과 명시적 새 CLI 선택",candidates:[.init(id:"known",entry:entries[0],canQueryConversation:true),.init(id:"choose",entry:missing,conversations:[.init(id:"00000000-0000-4000-8000-000000000002",title:"선택할 기존 대화")],detail:"대화를 선택하거나 새 CLI 실행을 명시적으로 선택해주세요.")],capturesLiveSessions:true)
        for scheme in [ColorScheme.light,.dark] {
            try await render(SessionProfileEditor(draft:draft,resolve:{_ in draft.candidates[0]},save:{_ in},cancel:{}),name:scheme == .dark ? "editor-dark":"editor-light",width:700,height:620,scheme:scheme,root:root)
        }
        var pendingDraft = draft
        for i in pendingDraft.candidates.indices {
            pendingDraft.candidates[i].entry.agent = "codex"
            pendingDraft.candidates[i].pendingConversationLookup = true
            pendingDraft.candidates[i].canQueryConversation = true
        }
        let pendingCandidates = pendingDraft.candidates
        var queried: [String] = []
        try await render(SessionProfileEditor(draft:pendingDraft, resolve:{ id in
            queried.append(id)
            guard id == pendingCandidates[1].id else { throw AppError.message("Fixture tab unavailable") }
            var resolved = pendingCandidates[1]
            resolved.entry.cwd = "/새 작업 폴더/다른 프로젝트"
            resolved.conversations = []
            resolved.entry.conversationID = "00000000-0000-4000-8000-000000000002"
            return resolved
        },save:{_ in},cancel:{}), name:"editor-pending-lookup", width:700, height:620, scheme:.light,root:root,
            ready:{queried.count == pendingCandidates.count})
        guard queried == pendingCandidates.map(\.id) else { throw AppError.message("Unresolved tab blocked the next profile lookup") }
        print("PASS deferred tab lookup continues after an unavailable tab")
        var optionalLayout = draft
        optionalLayout.requestedLayout = true
        optionalLayout.candidates[0].entry.terminalTab = nil
        optionalLayout.candidates[0].entry.conversationID = "00000000-0000-4000-8000-000000000001"
        optionalLayout.candidates[1].entry.conversationID = "00000000-0000-4000-8000-000000000002"
        for scheme in [ColorScheme.light,.dark] {
            try await render(SessionProfileEditor(draft:optionalLayout,save:{_ in},cancel:{}),
                name:scheme == .dark ? "editor-layout-dark":"editor-layout-light",width:700,height:620,scheme:scheme,root:root)
        }
        let dense = SessionProfileDraft(profileID: UUID(), name: "24개 세션", candidates: entries.enumerated().map {
            TerminalProfileCandidate(id: String($0.offset), entry: $0.element)
        }, capturesLiveSessions: true)
        for scheme in [ColorScheme.light, .dark] {
            try await render(SessionProfileEditor(draft:dense,save:{_ in},cancel:{}),name:scheme == .dark ? "editor-dense-dark":"editor-dense-light",width:700,height:620,scheme:scheme,root:root)
        }
        let choices = draft.candidates[1].conversations
        for (state, term) in [("title", "기존"), ("partial-id", "4000-8000"), ("empty", "일치하지 않음")] {
            for scheme in [ColorScheme.light, .dark] {
                try await render(VStack(alignment: .leading) {
                    SessionProfileConversationPicker(choices: choices, selection: .constant(""), query: .constant(term))
                }.padding(), name: "conversation-search-" + state + (scheme == .dark ? "-dark" : "-light"),
                width: 450, height: 150, scheme: scheme, root: root)
            }
        }
        var partial=draft
        partial.candidates[0].captureIssue = "배치를 읽는 동안 세션이 종료되었습니다."
        partial.candidates[0].entry.executionSettings = nil
        partial.candidates[1].entry.conversationID = "00000000-0000-4000-8000-000000000002"
        try await render(SessionProfileEditor(draft:partial,resolve:nil,save:{_ in},cancel:{}),name:"editor-partial",width:700,height:620,scheme:.light,root:root)
        var invalid=draft;invalid.candidates[0].entry.conversationID="bad-id";invalid.candidates[1].entry.conversationID="00000000-0000-4000-8000-000000000002"
        try await render(SessionProfileEditor(draft:invalid,save:{_ in},cancel:{}),name:"editor-invalid-light",width:700,height:620,scheme:.light,root:root)
        print("PASS native profile views: 700×480 / 860×640 / 1100×800 light/dark, access denied, Terminal closed, empty, long error and optional/invalid conversation editor; synthetic data only")
    }
    @MainActor static func render<V:View>(_ view:V,name:String,width:Int,height:Int,scheme:ColorScheme,root:URL,ready:(() -> Bool)? = nil) async throws {
        let host=NSHostingView(rootView:view.frame(width:CGFloat(width),height:CGFloat(height)).background(Color(nsColor:.windowBackgroundColor)).environment(\.colorScheme,scheme))
        host.frame=NSRect(x:0,y:0,width:width,height:height);host.appearance=NSAppearance(named:scheme == .dark ? .darkAqua:.aqua)
        let window=NSWindow(contentRect:host.frame,styleMask:[.borderless],backing:.buffered,defer:false);window.isReleasedWhenClosed=false;window.contentView=host
        if let ready {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            for _ in 0..<200 {
                if ready() { break }
                try await Task.sleep(for:.milliseconds(20))
            }
        }
        try await Task.sleep(for:.milliseconds(120))
        if let view=view as? SessionProfilesWindow {
            for _ in 0..<200 {
                if !view.controller.loading && !view.controller.resolvingRepositories {break}
                try await Task.sleep(for:.milliseconds(10))
            }
            guard !view.controller.loading && !view.controller.resolvingRepositories else {throw AppError.message("Profile render did not settle")}
        }
        host.layoutSubtreeIfNeeded();host.displayIfNeeded()
        guard let bitmap=host.bitmapImageRepForCachingDisplay(in:host.bounds) else {throw AppError.message("Native profile render missing")}
        host.cacheDisplay(in:host.bounds,to:bitmap)
        guard let png=bitmap.representation(using:.png,properties:[:]) else {throw AppError.message("Native profile PNG missing")}
        try png.write(to:root.appendingPathComponent(name+".png"));window.close()
    }
}
