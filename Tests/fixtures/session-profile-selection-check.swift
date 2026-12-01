import Foundation
import AutoApproveCore

private actor LaunchLog {
    var opened:[TerminalProfileEntry]=[]
    var reads=0
    func launch(_ entry:TerminalProfileEntry) -> String {opened.append(entry);return "/dev/ttys\(900+opened.count)"}
    func active() -> [TerminalProfileCandidate] {reads+=1;return opened.enumerated().map {.init(id:$0.element.id.uuidString,entry:$0.element,tty:"/dev/ttys\(901+$0.offset)")}}
}
@main struct ProfileSelectionCheck {
    @MainActor static func main() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-selection-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        func directory(_ path:String) throws -> String {let url=root.appendingPathComponent(path);try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true);return url.path}
        let api=try directory("one/api"),web=try directory("two/api"),nested=try directory("one/api/nested")
        _ = try directory("one/api/.git");_ = try directory("two/api/.git")
        try Data("gitdir: /fixture/git-worktree".utf8).write(to:URL(fileURLWithPath:nested).appendingPathComponent(".git"))
        let sub=try directory("one/api/services/auth"),plain=try directory("plain")
        func entry(_ number:Int,_ agent:String,_ cwd:String,_ title:String) -> TerminalProfileEntry {
            .init(title:title,agent:agent,cwd:cwd,conversationID:String(format:"00000000-0000-4000-8000-%012d",number))
        }
        var entries=[entry(1,"codex",api,"결제 API"),entry(2,"claude",sub,"인증"),entry(3,"codex",web,"웹"),entry(4,"claude",web,"화면"),entry(5,"codex",nested,"Nested"),entry(6,"claude",plain,"문서")]
        let first=UUID(),second=UUID()
        for i in 0..<4 {entries[i].terminalTab = .init(window:i<2 ? first:second,windowOrder:i<2 ? 0:2,tabOrder:i%2,selected:i%2==0)}
        entries[5].host = .iterm
        // Even imported iTerm metadata cannot masquerade as a captured Terminal window.
        entries[5].terminalTab=entries[0].terminalTab
        let repositories=SessionProfileEntryFilter.repositories(for:entries.map(\.cwd)+[root.appendingPathComponent("missing").path])
        var checks=0
        func check(_ value:Bool,_ message:String) throws {guard value else {throw AppError.message(message)};checks+=1}
        try check(repositories[sub]==api,"Subdirectory must use the nearest repo")
        try check(repositories[nested]==nested,"Worktree/nested marker must retain its own root")
        try check(repositories[plain]==plain,"Non-repo fallback must use the exact folder")
        try check(Set(repositories.values).contains(web),"Same-name repositories retain exact paths")
        var filter=SessionProfileEntryFilter();filter.agent = .codex
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[0],entries[2],entries[4]].map(\.id),"Codex filter")
        filter.agent = .claude;filter.repository=api
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[1].id],"Agent and repository intersection")
        filter.agent = .all;filter.query="인증"
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[1].id],"Unicode title search")
        filter.query="000000000001"
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[0].id],"Conversation ID search")
        filter = .init();filter.ascending=false
        try check(filter.entries(entries,repositories:repositories).map(\.id)==entries.reversed().map(\.id),"Reverse saved display order")
        filter.order = .title
        let descending=filter.entries(entries,repositories:repositories);filter.ascending=true
        try check(descending.map(\.id)==filter.entries(entries,repositories:repositories).reversed().map(\.id),"Title sort direction")
        let firstKey=SessionProfileEntryFilter.windowKey(entries[0]),secondKey=SessionProfileEntryFilter.windowKey(entries[2])
        let choices=SessionProfileEntryFilter.windows(for:entries)
        try check(choices.map(\.title)==["Terminal 창 1 · 2개","Terminal 창 3 · 2개","Terminal · 창 정보 없음 · 1개","iTerm2 · 창 정보 없음 · 1개"],"Window choices retain saved sparse numbering and explicit host-specific unknown groups")
        filter = .init();filter.window=firstKey
        try check(filter.active && filter.entries(entries,repositories:repositories).map(\.id)==[entries[0].id,entries[1].id],"Window filter uses exact saved UUID and excludes other hosts")
        filter.agent = .claude;filter.repository=api;filter.query="인증"
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[1].id],"Window, agent, repository and Unicode search intersect")
        filter.window=secondKey
        try check(filter.entries(entries,repositories:repositories).isEmpty,"A conflicting window keeps an empty intersection")
        filter = .init();filter.window="terminal:unknown"
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[4].id],"Legacy Terminal group excludes iTerm and known windows")
        filter.window="iterm:unknown"
        try check(filter.entries(entries,repositories:repositories).map(\.id)==[entries[5].id],"iTerm unknown group does not guess Terminal metadata")
        filter = .init();filter.order = .window
        try check(filter.entries(Array(entries.reversed()),repositories:repositories).map(\.id)==entries.map(\.id),"Window sorting uses saved window and tab order")
        filter.ascending=false
        try check(filter.entries(entries,repositories:repositories).map(\.id)==entries.reversed().map(\.id),"Reverse window sorting")
        let store=TerminalProfileStore(directory:root.appendingPathComponent("profiles"))
        let profile=try store.save(.init(name:"Selection fixture",entries:entries))
        let other=try store.save(.init(name:"Other",entries:[entry(7,"codex",plain,"Other")]))
        let before=try TerminalProfileStore.read(store.file(profile.id)),log=LaunchLog()
        let controller=SessionProfilesController(store:store,capture:{throw AppError.message("Unexpected capture")},activeSessions:{try await Task.sleep(for:.milliseconds(50));return await log.active()},launch:{entry,_ in await log.launch(entry)})
        await controller.reload();controller.selectedID=profile.id;await controller.waitForRepositories()
        let cancelLog = LaunchLog()
        let cancellable = SessionProfilesController(store:store, capture:{ [] }, activeSessions:{
            try await Task.sleep(for:.seconds(10))
            return await cancelLog.active()
        }, launch:{entry,_ in await cancelLog.launch(entry)})
        let pending = Task { await cancellable.restore(profile, selected:Set(entries.map(\.id))) }
        while cancellable.restoreTask == nil { await Task.yield() }
        cancellable.cancelRestore()
        await pending.value
        try check(!cancellable.busy && cancellable.restoreTask == nil && cancellable.error == nil, "Cancellation returns the controller to a ready state")
        try check(await cancelLog.opened.isEmpty && cancellable.message?.contains("중단") == true,"A cancelled restore must not dispatch the first CLI")

        let windowLog=LaunchLog()
        let windows=SessionProfilesController(store:store,capture:{[]},activeSessions:{try await Task.sleep(for:.milliseconds(50));return await windowLog.active()},launch:{entry,_ in await windowLog.launch(entry)})
        await windows.reload();windows.selectedID=profile.id;await windows.waitForRepositories()
        windows.entryFilter.window=firstKey;windows.entryFilter.order = .window;windows.entryFilter.ascending=false
        let restoreWindow=Task {await windows.restoreSelection()}
        while !windows.busy {await Task.yield()}
        windows.entryFilter.window=secondKey
        await restoreWindow.value
        try check(await windowLog.opened.map(\.id)==[entries[0].id,entries[1].id],"Window target is fixed before awaits and reverse display keeps original tab launch order")
        windows.selectVisible(false)
        try check(windows.selectedEntries.count==4 && !windows.canRestoreSelection,"Bulk deselect changes only the displayed window")
        windows.selectVisible(true);await windows.restoreSelection()
        try check(await windowLog.opened.map(\.id)==Array(entries.prefix(4)).map(\.id),"Switching window restores only its missing two tabs")
        windows.entryFilter.window="missing-window"
        let windowReads=await windowLog.reads
        await windows.restoreSelection()
        try check(await windowLog.reads==windowReads && !windows.canRestoreSelection,"A vanished window cannot broaden restore or query active sessions")
        windows.selectedID=other.id;await windows.waitForRepositories()
        try check(windows.entryFilter.window.isEmpty && windows.windowChoices.count==1,"Switching profiles resets the saved window filter")
        controller.entryFilter.agent = .codex
        let task=Task {await controller.restoreSelection()}
        while !controller.busy {await Task.yield()}
        controller.entryFilter.agent = .claude
        await task.value
        try check(await log.opened.map(\.id)==[entries[0],entries[2],entries[4]].map(\.id),"Visible selection is captured before awaits; hidden Claude never launches")
        await controller.restoreSelection()
        try check(await log.opened.count==6,"Switching to Claude restores only its three rows")
        await controller.restoreSelection()
        try check(await log.opened.count==6,"Restore receipts and exact active identities prevent duplicate launches")
        controller.entryFilter = .init();controller.entryFilter.repository=api
        controller.selectVisible(false)
        try check(controller.selectedVisibleIDs.isEmpty,"Bulk deselect applies to displayed repo rows")
        try check(controller.selectedEntries.count==4,"Bulk deselect preserves other repository checks")
        controller.selectVisible(true)
        try check(controller.selectedVisibleIDs==Set([entries[0].id,entries[1].id]),"Bulk select uses repo root plus subdirectory")
        controller.entryFilter.query="no matching session"
        let reads=await log.reads
        await controller.restoreSelection()
        try check(await log.reads==reads,"Empty filter cannot even start active-session lookup")
        controller.entryFilter = .init();controller.entryFilter.order = .title;controller.entryFilter.ascending=false
        try check(controller.selectedVisibleIDs==Set(entries.map(\.id)),"Sorting keeps selections by ID")
        controller.selectedID=other.id
        try check(!controller.canRestoreSelection,"Repository loading disables restore synchronously")
        await controller.waitForRepositories()
        try check(controller.selectedEntries==Set(other.entries.map(\.id)) && controller.entryFilter == .init(),"Profile switch resets only to the new profile")
        controller.selectedID=profile.id;controller.selectedID=other.id;await controller.waitForRepositories()
        try check(controller.repositoryChoices==[plain],"Late repo results cannot replace a newer profile")
        try check(try TerminalProfileStore.read(store.file(profile.id))==before,"Filter/sort/restore do not rewrite saved profile content")
        controller.selectAutosaveProfile(profile.id)
        await controller.reload()
        try check(controller.autosaveProfileID == profile.id && controller.selectedID == other.id, "The persisted autosave target is independent of the selected sidebar row")
        controller.selectAutosaveProfile(nil)
        try check(try store.autosaveProfileID() == nil, "Autosave can be disabled")
        var configured = other
        configured.entries[0].executionSettings = .init(model:"gpt-6.1-sol",reasoningEffort:"xhigh",serviceTier:"ultrafast")
        controller.edit(other); try await controller.save(configured)
        let savedSettings = try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(configured.id)))
        try check(savedSettings.schema == 4 && savedSettings.entries[0].usesProfileReasoningEffort == true && savedSettings.entries[0].executionSettings == configured.entries[0].executionSettings,"Production editor save preserves schema 4 execution settings")
        await controller.waitForRepositories(); await controller.restoreSelection()
        try check(await log.opened.contains { $0.id == configured.entries[0].id && $0.executionSettings == configured.entries[0].executionSettings },"Controller restore forwards model, reasoning and speed to the launcher")
        var current=entry(20,"agy",plain,"Antigravity")
        current.executionSettings = .init(model:"original",reasoningEffort:"high")
        current.terminalTab = .init(window:UUID(),windowOrder:0,tabOrder:1)
        let original=current
        var member=SessionGroupMember(agent:.agy,title:"그룹장",cwd:plain,conversationID:current.conversationID)
        member.runtimeID="runtime"
        let group=SessionGroup(name:"Current",members:[member],leaderMemberID:member.id)
        var terminalAvailable=true, groupReads=0
        let live=SessionProfilesController(store:store,capture:{
            guard terminalAvailable else { throw AppError.message("Terminal closed") }
            return [.init(id:"runtime",entry:current)]
        },captureGroups:{ candidates in
            groupReads += 1
            return TerminalProfileGroup.capture([group],candidates:candidates)
        })
        await live.captureCurrent()
        let capture=live.draft!
        let chosen=TerminalSessionProfile(id:capture.profileID,name:"Current",entries:[original])
        current.conversationID=UUID().uuidString.lowercased()
        current.executionSettings=nil
        terminalAvailable=false
        try await live.save(chosen)
        let persisted=try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(chosen.id)))
        try check(persisted.entries==[original] && groupReads==1,"Save preserves the displayed conversation, settings and position after Terminal closes")
        try check(live.selected?.entries == persisted.entries,"Reloading the just-saved selection keeps the displayed reasoning setting offline")
        try check(persisted.groups?.first?.group.members.first?.conversationID == original.conversationID,"Antigravity group role survives selection")
        let command=try persisted.entries[0].resumeCommand()
        try check(command.contains("'agy' '--conversation' '"+original.conversationID+"'") && !command.contains("CLAUDE_CONFIG_DIR"),"Antigravity resume uses its CLI grammar")
        terminalAvailable=true
        await live.captureCurrent()
        let manual=live.draft!
        var selected=manual.candidates[0].entry
        selected.conversationID=UUID().uuidString.lowercased()
        try await live.save(.init(id:manual.profileID,name:"Manual",entries:[selected]))
        let savedManual=try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(manual.profileID)))
        try check(savedManual.entries[0].conversationID==selected.conversationID,"Manual conversation choice survives fresh capture")
        let records=ProcessDiscovery.parse("100501 1 profile1 100501 100501 Wed Oct 28 12:00:00 2026 /fixture/codex")
        let record=records[0],conversation=UUID().uuidString.lowercased()
        let engine=try ApprovalEngine(paths:.init(directory:root.appendingPathComponent("engine")),processReader:{records},
            codexGroupReader:{_ in .init(threadID:conversation,database:"/fixture/.codex/state_5.sqlite")})
        defer {engine.stop()}
        let session=AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:plain,terminal:.iterm)
        engine.updateDiscovery([session],records:records)
        let candidates=try await engine.terminalProfileCandidates()
        try check(candidates.first?.entry.conversationID==conversation,"Profile capture uses the verified conversation from group discovery")
        var pinned=entry(21,"codex",plain,"Stored")
        pinned.terminalTab = .init(window:UUID(),windowOrder:2,tabOrder:3,selected:true)
        let oldProfile=try store.save(.init(name:"Pinned",entries:[pinned]))
        var liveEntry=pinned
        liveEntry.id=UUID()
        liveEntry.terminalTab=nil
        var requests:[Bool]=[]
        let captures=SessionProfilesController(store:store,capture:{throw AppError.message("Unexpected restoration")},
            captureForSaving:{layout,savedEntries in
                if !layout {try check(savedEntries.first?.terminalTab == pinned.terminalTab,"Saved slot reaches capture")}
                requests.append(layout)
                if layout {throw AppError.message("Layout unavailable")}
                return [.init(id:"live",entry:liveEntry)]
            })
        await captures.captureCurrent(replacing:oldProfile)
        let quick=captures.draft!
        try check(quick.candidates[0].entry.terminalTab==pinned.terminalTab,"Matching conversation previews its saved arrangement")
        try await captures.save(.init(id:quick.profileID,name:quick.name,entries:quick.candidates.map(\.entry)))
        let retained=try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(quick.profileID)))
        try check(retained.entries[0].terminalTab==pinned.terminalTab,"Quick save retains only a matching arrangement")
        try check(requests == [false],"Save uses the captured rows without another read")
        await captures.captureCurrent(replacing:retained)
        let changing=captures.draft!
        liveEntry.conversationID=UUID().uuidString.lowercased()
        try await captures.save(.init(id:changing.profileID,name:changing.name,entries:changing.candidates.map(\.entry)))
        let changed=try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(changing.profileID)))
        try check(changed.entries == changing.candidates.map(\.entry) && requests == [false,false],"Changing the live conversation leaves the saved snapshot intact")
        let bytes=try TerminalProfileStore.read(store.file(changed.id))
        await captures.captureCurrent(replacing:changed,readWindowLayout:true)
        try check(requests.last==true && captures.error=="Layout unavailable" && captures.draft==nil,"Exact layout errors stay visible")
        try check(try TerminalProfileStore.read(store.file(changed.id))==bytes,"Failed exact capture leaves the existing profile intact")
        var queries = [String]()
        let lookup = SessionProfilesController(store:store,capture:{[]},captureForSaving:{_,_ in
            [.init(id:"selected",entry:liveEntry,canQueryConversation:true), .init(id:"other",entry:pinned)]
        },queryConversation:{candidate in
            queries.append(candidate.id)
            var result = candidate
            result.entry.conversationID = conversation
            return result
        })
        await lookup.captureCurrent()
        let lookupDraft = lookup.draft!
        do { _ = try await lookup.resolveConversation(draftID:UUID(),rowID:"selected"); throw AppError.message("Accepted stale editor") }
        catch { try check(queries.isEmpty,"Stale editor cannot run a query") }
        let resolved = try await lookup.resolveConversation(draftID:lookupDraft.id,rowID:"selected")
        try check(queries == ["selected"] && resolved.entry.conversationID == conversation,"Only the selected runtime was queried")
        try check(lookup.draft?.candidates[0].entry.id == liveEntry.id && lookup.draft?.candidates[1].entry.conversationID == pinned.conversationID,"Other rows and entry identities survive a query")
        print("PASS \(checks) profile selection checks; production controller/restorer, exact repo roots, hidden-row exclusion, draft-free filter state, no real Terminal launch")
    }
}
