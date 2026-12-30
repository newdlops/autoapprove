import Foundation
import Darwin
import CSQLite
import os
import JavaScriptCore
import AutoApproveCore

private actor ProfileConversationReads {
    var lists=0
    func read() -> [CodexQueueConversation] {lists+=1;return [.init(id:"00000000-0000-4000-8000-000000000001",title:"직접 선택할 대화")]}
}

private func profileEntry(_ agent:String="codex",cwd:String="/tmp/profile-project",host:TerminalProfileEntry.Host = .terminal) -> TerminalProfileEntry {
    .init(title:"프로필 창 · "+agent,agent:agent,cwd:cwd,conversationID:UUID().uuidString.lowercased(),host:host)
}
private func unwrap<T>(_ value:T?) throws -> T {guard let value else {throw AppError.message("Expected profile test value")};return value}
private actor ProfileLaunchRecorder {
    var keys:[String]=[]
    func add(_ key:String) {keys.append(key)}
}
private actor FreshProfileLaunchRecorder {
    var anchors:[String?]=[]
    var commands:[String]=[]
    func launch(_ entry:TerminalProfileEntry,_ anchor:String?) throws -> String {
        commands.append(try entry.resumeCommand());anchors.append(anchor)
        return "/dev/ttys\(980+commands.count-1)"
    }
}
private final class ProfileLaunchEffects: @unchecked Sendable {
    private let lock=NSLock()
    private var values:[String]=[]
    func record(_ value:String) {lock.lock();defer {lock.unlock()};values.append(value)}
    var calls:[String] {lock.lock();defer {lock.unlock()};return values}
}
private final class ProfileReadFixture: @unchecked Sendable {
    let records:[ProcessRecord]
    private let lock=NSLock()
    private var reads=0
    init(_ records:[ProcessRecord]) {self.records=records}
    func read() -> [ProcessRecord] {lock.lock();defer {lock.unlock()};reads += 1;return reads == 1 ? records:[]}
}

extension ApprovalTests {
    func testProfileRestoresGeometryOnceAndDiscardsPreviousTerminalReceipts() async throws {
        actor Owner {
            var pid:Int32=31
            func read()->TerminalProcessIdentity {.init(pid:pid,startedSeconds:1,startedMicroseconds:0)}
            func restart(){pid+=1}
        }
        let owner=Owner(),restorer=TerminalProfileRestorer(terminalProcess:{await owner.read()})
        let log=FreshProfileLaunchRecorder(),effects=ProfileLaunchEffects()
        let frame=try JSONDecoder().decode(TerminalWindowBounds.self,from:Data(#"{"x":-1200,"y":40,"width":1100,"height":720}"#.utf8))
        let group=UUID()
        var a=profileEntry(),b=profileEntry()
        a.terminalTab = .init(window:group,windowOrder:0,tabOrder:0,bounds:frame)
        b.terminalTab = .init(window:group,windowOrder:0,tabOrder:1,bounds:frame)
        let saved=try TerminalProfileStore.encode(.init(name:"배치",entries:[a,b]))
        let profile=try TerminalProfileStore.decode(saved)
        try expectEqual(profile.entries.map(\.terminalTab?.bounds),[frame,frame])
        func restore() async throws -> [TerminalProfileRestoreResult.Phase] {
            try await restorer.restore(profile,selected:Set(profile.entries.map(\.id)),active:[],
                directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await log.launch($0,$1)},placeWindow:{tty,bounds in
                    try expectEqual(bounds,frame);effects.record(tty)
                }).map(\.phase)
        }
        try expectEqual(try await restore(),[.opened,.opened])
        try expectEqual(try await restore(),[.alreadyOpen,.alreadyOpen])
        await owner.restart()
        try expectEqual(try await restore(),[.opened,.opened])
        try expectEqual(effects.calls,["/dev/ttys980","/dev/ttys982"])
        try expectEqual(await log.anchors,[nil,"/dev/ttys980",nil,"/dev/ttys982"])
        var invalid=a
        invalid.terminalTab?.bounds=try JSONDecoder().decode(TerminalWindowBounds.self,from:Data(#"{"x":0,"y":0,"width":-1,"height":500}"#.utf8))
        try expectThrows(invalid.validated())
    }

    func testTerminalProfilesMultiplePrivateFilesAndRestart() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profiles-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let store=TerminalProfileStore(directory:directory)
        try expectEqual(try store.list().profiles.count,0)
        let first=try store.save(.init(name:"  업무 개발  ",entries:[profileEntry(),profileEntry("claude",host:.iterm)]))
        let second=try store.save(.init(name:"개인 작업",entries:[profileEntry()]))
        try expectEqual(first.name,"업무 개발")
        let restored=TerminalProfileStore(directory:directory),listed=try restored.list()
        try expectEqual(Set(listed.profiles.map(\.id)),Set([first.id,second.id]));try expect(listed.warnings.isEmpty)
        var renamed=first;renamed.name="변경한 프로필";renamed.savedAt=Date().addingTimeInterval(1)
        _ = try store.save(renamed)
        try expectEqual(try restored.list().profiles.count,2)
        let imported=try store.importFile(store.file(first.id))
        try expect(imported.id != first.id);try expectEqual(imported.entries,first.entries)
        try expectEqual(try restored.list().profiles.count,3)
        let attributes=try FileManager.default.attributesOfItem(atPath:store.file(first.id).path)
        try expectEqual((attributes[.posixPermissions] as? NSNumber)?.intValue,0o600)
        try expectEqual(try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(second.id))).entries,second.entries)
        let json=String(decoding:try TerminalProfileStore.encode(first),as:UTF8.self)
        for key in ["pid","tty","token","password","prompt","command","transcript"] {try expect(!json.contains("\""+key+"\""),"Profiles contain resumable metadata only")}
        try expectEqual(try TerminalProfileStore(directory:directory).list().profiles.count,3)
    }

    func testTerminalProfilesRejectMalformedUnsafeAndDuplicateFiles() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-invalid-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let store=TerminalProfileStore(directory:directory),entry=profileEntry(),valid=try store.save(.init(name:"기존",entries:[entry]))
        let original=try TerminalProfileStore.read(store.file(valid.id))
        for bad in ["",String(repeating:"가",count:81),"잘못된\n이름"] {var value=valid;value.name=bad;try expectThrows(try store.save(value))}
        var future=valid;future.schema=5;try expectThrows(try store.save(future))
        var duplicate=valid;duplicate.entries += [entry];try expectThrows(try store.save(duplicate))
        var unknown=entry;unknown.agent="shell";try expectThrows(try unknown.resumeCommand())
        unknown=entry;unknown.conversationID="--last";try expectThrows(try unknown.resumeCommand())
        unknown=entry;unknown.cwd="relative";try expectThrows(try unknown.resumeCommand())
        unknown=entry;unknown.providerHome="/tmp/\ncommand";try expectThrows(try unknown.resumeCommand())
        try expectThrows(try TerminalProfileStore.decode(Data(repeating:32,count:TerminalProfileStore.maximumBytes+1)))
        try expectThrows(try TerminalProfileStore.decode(Data("invalid JSON".utf8)))
        try expectEqual(try TerminalProfileStore.read(store.file(valid.id)),original)
        let malformed=directory.appendingPathComponent(UUID().uuidString.lowercased()+".autoapprove-profile.json")
        try Data("broken".utf8).write(to:malformed)
        try expectEqual(try store.list().profiles.count,1);try expectEqual(try store.list().warnings.count,1)
        let link=directory.appendingPathComponent("profile-link.json")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:store.file(valid.id))
        try expectThrows(try TerminalProfileStore.read(link))
        let linkedDirectory=directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at:linkedDirectory,withDestinationURL:directory)
        try expectThrows(try TerminalProfileStore(directory:linkedDirectory).list())
    }

    func testTerminalProfileFixedCommandsAndNativeHostContracts() throws {
        var entry=profileEntry(cwd:"/tmp/한글 '$HOME; touch /not-run'")
        let home="/tmp/provider ' $(not-run)"
        entry.providerHome=home
        let command=try entry.resumeCommand()
        try expect(command.contains("'codex' 'resume' '"+entry.conversationID+"'"))
        try expectFalse(command.contains("&& exec "),"Codex restoration must retain the interactive shell")
        try expect(command.contains("'CODEX_HOME="));try expect(command.contains("'\\''"))
        for forbidden in ["--last","--yolo","dangerously","이어서","continue this"] {try expect(!command.contains(forbidden))}
        for host in TerminalProfileEntry.Host.allCases {
            entry.host=host
            let context=JSContext()!,calls=NSMutableArray();var exception:String?
            context.exceptionHandler={_,value in exception=value?.toString()}
            let record:@convention(block) (String)->Void = {calls.add($0)}
            context.setObject(record,forKeyedSubscript:"record" as NSString)
            context.evaluateScript("""
                const fixtureTab={tty:()=>'/dev/ttys099'};
                const fixtureApp={running:()=>true,frontmost:()=>false,activate:()=>record('activate'),doScript:command=>{record(command);return fixtureTab;},createWindowWithDefaultProfile:options=>{record(options.command);return {currentSession:()=>fixtureTab};}};
                function Application(name){record(name);return fixtureApp;}
                """)
            let result=context.evaluateScript(try TerminalProfileLauncher.script(entry))?.toString()
            try expect(exception==nil,exception ?? "Native host contract");try expectEqual(result,#"{"tty":"/dev/ttys099"}"#)
            try expectEqual(calls.filter {($0 as? String)==command}.count,1)
            try expect(!calls.contains("activate"))
            context.evaluateScript("fixtureApp.frontmost=()=>true;fixtureApp.windows=()=>[{}];")
            let foreground=try JSONSerialization.jsonObject(with:Data(context.evaluateScript(try TerminalProfileLauncher.script(entry))!.toString()!.utf8)) as! [String:Any]
            try expectEqual(foreground["tty"] as? String,"/dev/ttys099")
            try expectEqual(calls.filter {($0 as? String)==command}.count,2)
            try expect(calls.contains(host == .terminal ? "com.apple.Terminal":"com.googlecode.iterm2"))
        }
        entry.host = .terminal
        for afterDispatch in [false,true] {
            let context=JSContext()!
            context.evaluateScript("""
                const fixtureApp={running:()=>true,frontmost:()=>false,activate:()=>{},doScript:()=>{throw Error('Error');},settingsSets:{byName:()=>{throw Error('Error');}}};
                function Application(){return fixtureApp;}
                """)
            var failing=entry
            if !afterDispatch {failing.terminalTab = .init(window:UUID(),windowOrder:0,tabOrder:0,settingsName:"Missing")}
            let result=context.evaluateScript(try TerminalProfileLauncher.script(failing))!.toString()!
            let receipt=try JSONSerialization.jsonObject(with:Data(result.utf8)) as! [String:Any]
            try expectEqual(receipt["commandAttempted"] as? Bool,afterDispatch)
            try expect((receipt["error"] as? String)?.contains(afterDispatch ? "명령 전달":"연결 준비") == true)
        }
        entry.agent="claude";try expect(try entry.resumeCommand().contains("'claude' '--resume'"))
        try expect(try entry.resumeCommand().contains("'CLAUDE_CONFIG_DIR="))
    }

    func testTerminalProfileFreshCLICommandsAndPrivateFiles() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aa-fresh-profile-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        var codex=profileEntry(cwd:"/tmp/fresh-workspace");codex.conversationID=" \n "
        let normalized=try codex.validated()
        try expectEqual(normalized.conversationID,"");try expect(!normalized.resumesConversation)
        try expectEqual(try normalized.resumeCommand(),"cd -- '/tmp/fresh-workspace' && 'env' '-u' 'AUTOAPPROVE_NATIVE_RUNTIME_ROOT' '-u' 'AUTOAPPROVE_SELECTED_TRANSITION_SOCKET' 'codex'")
        var claude=normalized;claude.id=UUID();claude.agent="claude"
        try expect(try claude.resumeCommand().contains("'CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY=1'"))
        try expect(try claude.resumeCommand().contains("'env' '-u' 'CLAUDE_CONFIG_DIR'"))
        claude.providerHome="/tmp/provider with space"
        try expect(try claude.resumeCommand().contains("'CLAUDE_CONFIG_DIR=/tmp/provider with space' 'AUTOAPPROVE_CLAUDE_PROMPT_BRIDGE=") && claude.resumeCommand().contains("'claude' '--plugin-dir'"),
                        "Claude restoration must retain the interactive shell so the session can restart in its own tab")
        var another=normalized;another.id=UUID()
        try expect(normalized.key != another.key,"Separate tabs in one folder have distinct launch receipts")
        var moved=normalized;moved.cwd="/tmp/other-workspace";try expect(moved.key != normalized.key)
        let store=TerminalProfileStore(directory:root),saved=try store.save(.init(name:"폴더와 CLI",entries:[normalized,another,claude]))
        try expectEqual(try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(saved.id))).entries,saved.entries)
        for value in [normalized,claude] {for host in TerminalProfileEntry.Host.allCases {
            var entry=value;entry.host=host
            let context=JSContext()!
            context.evaluateScript("""
            var commands=[];const tab={tty:()=>'/dev/ttys099'};
            function Application(){return {running:()=>true,frontmost:()=>false,activate:()=>{},doScript:command=>{commands.push(command);return tab;},createWindowWithDefaultProfile:options=>{commands.push(options.command);return {currentSession:()=>tab};}};}
            """)
            let result=context.evaluateScript(try TerminalProfileLauncher.script(entry))?.toString()
            try expectNil(context.exception);try expectEqual(result,#"{"tty":"/dev/ttys099"}"#)
            try expectEqual(context.evaluateScript("commands.length")?.toInt32(),1)
            let command = context.evaluateScript("commands[0]")!.toString()!
            let expected = try entry.resumeCommand()
            let channel = #"(?<=claude-prompt-bridge/)[0-9A-F-]{36}(?=')"#
            try expectEqual(command.replacingOccurrences(of: channel, with: "channel", options: .regularExpression),
                            expected.replacingOccurrences(of: channel, with: "channel", options: .regularExpression))
            if entry.agent == "claude" { try expect(command != expected) }
        }}
        var specific=normalized;specific.conversationID=" 00000000-0000-4000-8000-000000000001 "
        try expectEqual(try specific.validated().conversationID,"00000000-0000-4000-8000-000000000001")
        try expect(try specific.resumeCommand().contains("'codex' 'resume'"))
    }

    func testProfileSavingWithUnavailableLayout() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = ProcessDiscovery.parse("""
        106791 1 ttys321 106791 106791 Wed Oct 28 12:00:00 2026 /fixture/claude
        106792 1 ttys322 106792 106792 Wed Oct 28 12:00:00 2026 /fixture/claude
        106793 1 ttys323 106793 106793 Wed Oct 28 12:00:00 2026 /fixture/claude
        """)
        let sessions = records.map { record in
            var row = AgentSession(id:record.key,agent:.claude,pid:record.pid,started:record.started,
                                   tty:"/dev/"+record.tty,cwd:"/fixture/project",terminal:.terminal)
            row.providerID = UUID().uuidString.lowercased()
            return row
        }
        let registered = sessions.map { ClaudeSessionRegistration(processID:$0.id,kind:"interactive",
            activity:.init(providerID:$0.providerID!,status:"idle",changedAt:Date())) }
        let tabs = sessions.enumerated().map { index, session in
            var row = TerminalProfileTabSnapshot(tty:session.tty,windowID:UInt32(50+index),windowOrder:index,tabOrder:0,selected:true)
            row.tabLabel = "project"
            return row
        }
        let group = TerminalNativeTabGroup(id:1,tabs:[1,2,3],selected:2)
        let partial = try TerminalProfileNativeCapture.capture(tabs,visible:[51:group],standalone:[],
                                                               labels:[1:"project",2:"project",3:"project"],availableOnly:true)
        try expectEqual(partial.map(\.tty),[sessions[1].tty])
        try expectEqual(partial.map(\.tabOrder),[1])
        let shared = try TerminalProfileNativeCapture.capture(tabs,visible:[51:group],standalone:[],
                                                              labels:[1:"project",2:"active",3:"shell"],availableOnly:true)
        try expectEqual(shared,partial,"Two windows must not claim the same tab")
        for scenario in ["partial","denied","invalid","cancel"] {
            let root = directory.appendingPathComponent(scenario)
            let engine = try ApprovalEngine(paths:.init(directory:root),claudeRegistryReader:{_ in registered},
                processReader:{records},profileExecutionSettingsReader:{_ in nil},terminalProfileLayoutReader:{ _ in
                    switch scenario {
                    case "denied": throw TerminalProfileAccessError.accessibilityDenied
                    case "invalid": return partial + partial
                    case "cancel": throw CancellationError()
                    default: return partial
                    }
                })
            defer { engine.stop() }
            engine.updateDiscovery(sessions,records:records,claudeRegistrations:registered)
            do {
                let rows = try await engine.terminalProfileSaveCandidates(readWindowLayout:true)
                try expect(scenario != "cancel")
                try expectEqual(rows.count,3)
                try expect(rows.allSatisfy { $0.captureIssue == nil && $0.entry.cwd == "/fixture/project" })
                try expectEqual(rows.compactMap { $0.entry.terminalTab?.tabOrder },scenario == "partial" ? [1] : [])
                let profile = try TerminalSessionProfile(name:scenario,entries:rows.map(\.entry)).validatedForSaving(newCLIIDs:[])
                let store = TerminalProfileStore(directory:root.appendingPathComponent("profiles"))
                let saved = try store.save(profile)
                let read = try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(saved.id)))
                try expectEqual(Set(read.entries.map(\.conversationID)),Set(sessions.compactMap(\.providerID)))
            } catch is CancellationError { try expectEqual(scenario,"cancel") }
        }
    }

    func testTerminalProfileFocusPreservation() async throws {
        let bar=TerminalNativeTabGroup(id:8,tabs:[11,12],selected:12)
        var left=TerminalProfileTabSnapshot(tty:"/dev/ttys410",windowID:81,windowOrder:1,tabOrder:0,selected:true)
        left.tabLabel="First"
        let right=TerminalProfileTabSnapshot(tty:"/dev/ttys411",windowID:82,windowOrder:0,tabOrder:0,selected:true)
        let captured=try TerminalProfileNativeCapture.capture([left,right],visible:[82:bar],standalone:[],labels:[11:"First",12:"Second"])
        try expectEqual(captured.map(\.selected),[false,true])
        try expectEqual(captured.map(\.tabOrder),[0,1])
        let mixed = TerminalNativeTabGroup(id: 8, tabs: [9, 11, 10, 12], selected: 12)
        let sparse = try TerminalProfileNativeCapture.capture([left, right], visible: [82: mixed], standalone: [], labels: [9: "Shell 1", 11: "First", 10: "Shell 2", 12: "Second"])
        try expectEqual(sparse.map(\.tabOrder), [1, 3], "Shell tabs count in saved ordinals")

        try expectEqual(Set(captured.map(\.windowID)).count,1)
        try expectThrows(try TerminalProfileNativeCapture.capture([left,right],visible:[82:bar],standalone:[],labels:[11:"First",12:"First"]))

        let group=UUID(),restorer=TerminalProfileRestorer(),launches=FreshProfileLaunchRecorder(),selections=ProfileLaunchRecorder()
        var a=profileEntry(),b=profileEntry(),c=profileEntry()
        a.terminalTab = .init(window:group,windowOrder:0,tabOrder:0,selected:true)
        b.terminalTab = .init(window:group,windowOrder:0,tabOrder:1)
        c.terminalTab = .init(window:group,windowOrder:0,tabOrder:2)
        let profile=TerminalSessionProfile(name:"tabs",entries:[a,b,c])
        let select: @Sendable (String,String) async throws -> Void = { tty,previous in await selections.add(tty+" "+previous) }
        _ = try await restorer.restore(profile,selected:[a.id,b.id],active:[],directoryExists:{_ in true},
            launch:{try await launches.launch($0,$1)},selectTab:select)
        try expectEqual(await selections.keys,["/dev/ttys980 /dev/ttys981"])
        _ = try await restorer.restore(profile,selected:[a.id,b.id,c.id],active:[a,b],activeTerminalTTYs:[a.key:"/dev/ttys980",b.key:"/dev/ttys981"],
            directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await launches.launch($0,$1)},selectTab:select)
        try expectEqual(await selections.keys.count,1,"Adding a sibling to an existing window must preserve its selection")
    }

    func testTerminalProfileFreshCLIRestoreKeepsTabsAndReceipts() async throws {
        let group=UUID(),log=FreshProfileLaunchRecorder(),restorer=TerminalProfileRestorer()
        var a=profileEntry();a.conversationID="";a.terminalTab = .init(window:group,windowOrder:0,tabOrder:0)
        var b=a;b.id=UUID();b.terminalTab?.tabOrder=1;b.terminalTab?.selected=true
        var unrelated=a;unrelated.id=UUID()
        let profile=TerminalSessionProfile(name:"같은 폴더의 두 CLI",entries:[a,b]),selected=Set([a.id,b.id])
        let first=try await restorer.restore(profile,selected:selected,active:[unrelated],directoryExists:{_ in true},launch:{try await log.launch($0,$1)})
        try expectEqual(first.map(\.phase),[.opened,.opened]);try expectEqual(await log.anchors.count,2)
        let anchors=await log.anchors;try expectNil(anchors[0]);try expectEqual(anchors[1],"/dev/ttys980")
        let commands=await log.commands;try expect(commands.allSatisfy {!$0.contains("'resume'") && !$0.contains("'--resume'")})
        let again=try await restorer.restore(profile,selected:selected,active:[unrelated],directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await log.launch($0,$1)})
        try expectEqual(again.map(\.phase),[.alreadyOpen,.alreadyOpen]);try expectEqual(await log.commands.count,2)
        let closed=try await restorer.restore(profile,selected:[a.id],active:[],directoryExists:{_ in true},terminalIsOpen:{$0 != "/dev/ttys980"},launch:{try await log.launch($0,$1)})
        try expectEqual(closed.first?.phase,.opened);try expectEqual(await log.anchors.last!,"/dev/ttys981")
        let uncertain=TerminalProfileRestorer()
        _ = try await uncertain.restore(profile,selected:[a.id],active:[],directoryExists:{_ in true},launch:{_,_ in throw AppError.message("uncertain launch")})
        let retry=try await uncertain.restore(profile,selected:[a.id],active:[],directoryExists:{_ in true},launch:{try await log.launch($0,$1)})
        try expectEqual(retry.first?.phase,.needsReview);try expectEqual(await log.commands.count,3)
    }

    func testTerminalProfileRestoreDeduplicationAndPartialFailure() async throws {
        let opened=ProfileLaunchRecorder(),first=profileEntry(),missing=profileEntry(cwd:"/missing"),ambiguous=profileEntry(cwd:"/ambiguous"),next=profileEntry("claude")
        let profile=TerminalSessionProfile(name:"복원",entries:[first,missing,ambiguous,next]),restorer=TerminalProfileRestorer()
        var unknown=ambiguous;unknown.conversationID=""
        let result=try await restorer.restore(profile,selected:Set(profile.entries.map(\.id)),active:[first,unknown],activeTerminalTTYs:[first.key:"/dev/ttys099"],directoryExists:{$0 != "/missing"},launch:{entry,_ in await opened.add(entry.key);return "/dev/fixture-profile"})
        try expectEqual(result.map(\.phase),[.alreadyOpen,.failed,.needsReview,.opened]);try expectEqual(await opened.keys.count,1)
        let again=try await restorer.restore(profile,selected:[next.id],active:[],terminalIsOpen:{_ in true},launch:{entry,_ in await opened.add(entry.key);return "/dev/fixture-profile"})
        try expectEqual(again.first?.phase,.alreadyOpen);try expectEqual(await opened.keys.count,1)
        let uncertain=profileEntry(),uncertainProfile=TerminalSessionProfile(name:"확인",entries:[uncertain])
        let failed=try await restorer.restore(uncertainProfile,selected:[uncertain.id],active:[],directoryExists:{_ in true},launch:{_,_ in throw AppError.message("lost acknowledgement")})
        try expectEqual(failed.first?.phase,.needsReview)
        let retry=try await restorer.restore(uncertainProfile,selected:[uncertain.id],active:[],directoryExists:{_ in true},launch:{entry,_ in await opened.add(entry.key);return "/dev/fixture-profile"})
        try expectEqual(retry.first?.phase,.needsReview);try expect(retry.first?.detail.contains("lost acknowledgement") == true,"Keep the original failure visible after retrying");try expectEqual(await opened.keys.count,1)
        for knownNotSent in [true,false] {
            let batchRestorer=TerminalProfileRestorer(),recorder=FreshProfileLaunchRecorder(),window=UUID()
            var batch=(0..<3).map {_ in profileEntry()}
            for index in batch.indices {batch[index].terminalTab = .init(window:window,windowOrder:0,tabOrder:index)}
            let failedID=batch[1].id
            let batchProfile=TerminalSessionProfile(name:"partial",entries:batch)
            let partial=try await batchRestorer.restore(batchProfile,selected:Set(batch.map(\.id)),active:[],directoryExists:{_ in true},launch:{entry,anchor in
                if entry.id==failedID {
                    throw RemoteHTTPError(409,"Terminal connection failed",diagnostics:knownNotSent ? ["command_delivery":"not_started"]:nil)
                }
                return try await recorder.launch(entry,anchor)
            })
            try expectEqual(partial.map(\.phase),knownNotSent ? [.opened,.failed,.opened]:[.opened,.needsReview,.needsReview])
            let targets=await recorder.anchors
            try expectEqual(targets,knownNotSent ? [nil,"/dev/ttys980"]:[nil])
            let retry=try await batchRestorer.restore(batchProfile,selected:Set(batch.map(\.id)),active:[],directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await recorder.launch($0,$1)})
            try expectEqual(retry.map(\.phase),knownNotSent ? [.alreadyOpen,.opened,.alreadyOpen]:[.alreadyOpen,.needsReview,.needsReview])
        }
        let closed=try await restorer.restore(profile,selected:[next.id],active:[],directoryExists:{_ in true},terminalIsOpen:{_ in false},launch:{entry,_ in await opened.add(entry.key);return "/dev/fixture-profile-new"})
        try expectEqual(closed.first?.phase,.opened);try expectEqual(await opened.keys.count,2)
        let beforeStart=profileEntry(),beforeProfile=TerminalSessionProfile(name:"권한",entries:[beforeStart])
        let denied=try await restorer.restore(beforeProfile,selected:[beforeStart.id],active:[],directoryExists:{_ in true},launch:{_,_ in throw RemoteHTTPError(403,"permission",diagnostics:["delivery":"not_started"])})
        try expectEqual(denied.first?.phase,.failed)
        let allowed=try await restorer.restore(beforeProfile,selected:[beforeStart.id],active:[],directoryExists:{_ in true},launch:{entry,_ in await opened.add(entry.key);return "/dev/fixture-profile-allowed"})
        try expectEqual(allowed.first?.phase,.opened);try expectEqual(await opened.keys.count,3)
    }

    func testTerminalProfileTabFailureNeverCreatesWindow() async throws {
        for diagnostics in [["delivery":"not_started","command_delivery":"not_started"],
                            ["command_delivery":"not_started","tab_creation":"unknown"]] {
            let calls=ProfileLaunchEffects(),entry=profileEntry("claude")
            var failed=false
            do {
                _ = try await TerminalProfileLauncher.launch(entry,anchorTTY:"/dev/ttys980",openTab:{anchor,_ in
                    calls.record("tab:"+anchor)
                    throw RemoteHTTPError(409,"fixture tab confirmation failed",diagnostics:diagnostics)
                },execute:{_,_ in
                    calls.record("conversation command")
                    return #"{"tty":"/dev/ttys981"}"#
                })
            } catch let error as RemoteHTTPError {
                failed=true;try expectEqual(error.diagnostics,diagnostics)
            }
            try expect(failed,"An unconfirmed tab must not be reported as a successful new window")
            try expectEqual(calls.calls,["tab:/dev/ttys980"],"Never run the conversation command through a new-window fallback")
        }
    }

    func testRestoreSavedSlotInOriginalWindow() throws {
        let data = Data(#"{"windows":[{"id":14,"ttys":["/dev/ttys010"]},{"id":32,"ttys":["/dev/ttys020","/dev/ttys021"]}]}"#.utf8)
        var slots = try JSONDecoder().decode(TerminalProfileSlots.self, from: data)
        var layout = TerminalProfileTabLayout(window: UUID(), windowOrder: 1, tabOrder: 1)
        slots.resolvePhysicalTabs(standalone: [14, 32], groups: [:])
        let dirs = [0: "/first", 1: "/second"]
        let terminal = TerminalProcessIdentity(pid: 91, startedSeconds: 12, startedMicroseconds: 34)
        slots.owner = terminal
        func target(_ anchor: String? = nil) -> (tty: String?, anchor: String?, windowID: UInt32?, requiredDirectory: String?) {
            slots.destination(layout, anchor: anchor, savedDirectories: dirs)
        }
        try expectNil(target().windowID, "An unrelated busy window cannot receive a restore")
        slots.shellDirectories = ["/dev/ttys020": "/first", "/dev/ttys021": "/other"]
        try expectNil(target().windowID, "A different working directory is not evidence of the saved layout")
        slots.shellDirectories["/dev/ttys021"] = "/second"
        try expectEqual(target().tty, "/dev/ttys021")
        try expectEqual(target().windowID, 32)
        try expectEqual(target().requiredDirectory, "/second")
        let rawTabs = Data(#"{"windows":[{"id":32,"ttys":["/dev/ttys021"]},{"id":14,"ttys":["/dev/ttys010"]},{"id":31,"ttys":["/dev/ttys020"]}]}"#.utf8)
        var native = try JSONDecoder().decode(TerminalProfileSlots.self, from: rawTabs)
        let strip = TerminalNativeTabGroup(id: 1, tabs: [2, 3], selected: 3)
        native.resolvePhysicalTabs(standalone: [14], groups: [32: strip])
        var cold = TerminalProfileTabLayout(window: UUID(), windowOrder: 0, tabOrder: 0)
        native.shellDirectories = ["/dev/ttys021": "/second"]
        try expectNil(native.destination(cold, anchor: nil, savedDirectories: [0: "/second"]).tty,
                      "The selected Apple Event window can mask a busy native sibling")
        native.shellDirectories["/dev/ttys020"] = "/first"
        try expectEqual(native.destination(cold, anchor: nil, savedDirectories: dirs).windowID, 31,
                        "Slot zero belongs to the hidden tab's scripting window")
        cold.tabOrder = 1
        let selected = native.destination(cold, anchor: "/dev/ttys020", savedDirectories: dirs)
        try expectEqual(selected.tty, "/dev/ttys021")
        try expectEqual(selected.windowID, 32)
        let duplicateRows = Data(#"{"windows":[{"id":32,"ttys":["/dev/ttys021"]},{"id":14,"ttys":["/dev/ttys020"]},{"id":31,"ttys":["/dev/ttys020"]}]}"#.utf8)
        var duplicated = try JSONDecoder().decode(TerminalProfileSlots.self, from: duplicateRows)
        duplicated.owner = terminal
        duplicated.resolvePhysicalTabs(standalone: [14], groups: [32: strip])
        var moved = TerminalProfileTabLayout(window: UUID(), windowOrder: 0, tabOrder: 0)
        moved.sourceProcess = terminal
        moved.sourceWindowID = 14
        moved.sourceTTY = "/dev/ttys020"
        let insertion = duplicated.destination(moved, anchor: "/dev/ttys021", savedDirectories: dirs)
        try expectNil(insertion.tty, "A repeated tty from a separate window is not a member of the selected strip")
        try expectEqual(insertion.anchor, "/dev/ttys021")
        try expectEqual(insertion.windowID, 32, "Append a new tab to the established window")
        native.resolvePhysicalTabs(standalone: [], groups: [32: strip])
        try expectNil(native.destination(cold, anchor: nil, savedDirectories: dirs).windowID,
                      "Two unaccounted windows do not identify an inactive tab")
        native.resolvePhysicalTabs(standalone: [14], groups: [32: TerminalNativeTabGroup(id: 1, tabs: [2, 3, 4], selected: 3)])
        try expectNil(native.destination(cold, anchor: nil, savedDirectories: dirs).tty,
                      "The entire native tab strip must be known")
        let context = JSContext()!
        context.evaluateScript("""
            const moved = {tty:()=>'/dev/ttys021'};
            const windows={byId:id=>({tabs:{whose:()=>()=>id===41?[moved]:[]},selectedTab:()=>moved,
                set bounds(value){throw Error('unexpected window mutation')}})};
            function Application(){return {running:()=>true,windows};}
            """)
        let placement = try TerminalProfileLauncher.placementScript(tty: "/dev/ttys021", windowID: 32, frame: .init(x: 0,y: 0,width: 600,height: 400))
        context.evaluateScript(placement)
        try expect(context.exception?.toString().contains("닫혔거나 이동") == true, "A moved tab must never reposition its new window")
        layout.windowOrder = 0
        layout.sourceWindowID = 32
        layout.sourceTTY = "/dev/ttys021"
        try expectNil(target().windowID, "A legacy window ID without a process lifetime is insufficient")
        layout.sourceProcess = TerminalProcessIdentity(pid: 91, startedSeconds: 11, startedMicroseconds: 34)
        try expectNil(target().windowID, "Terminal PID reuse invalidates saved window and device identities")
        layout.sourceProcess = terminal
        try expectEqual(target().tty, "/dev/ttys021")
        try expectNil(target("/dev/ttys010").tty, "An established group must never jump to a different window")
        try expectEqual(target("/dev/ttys010").windowID, 14)
        var sibling = layout
        sibling.sourceWindowID = 14
        sibling.sourceTTY = "/dev/ttys010"
        var missingOriginal = layout
        missingOriginal.sourceTTY = "/dev/ttys099"
        let grouped = slots.destination(missingOriginal, anchor: nil, savedDirectories: dirs, siblings: [sibling])
        try expectEqual(grouped.anchor, "/dev/ttys010")
        try expectEqual(grouped.windowID, 14)
        layout.sourceTTY = nil
        layout.tabOrder = 2
        let missing = target("/dev/ttys020")
        try expectNil(missing.tty)
        try expectEqual(missing.anchor, "/dev/ttys020")
        try expectEqual(missing.windowID, 32)
        let lost = target("/dev/ttys099")
        try expectNil(lost.tty)
        try expectEqual(lost.anchor, "/dev/ttys099")
        try expect(TerminalProfileTabOpener.sameWindowAfterAddingTab(anchor: 32, added: 36, before: [14,32], after: [14,36]))
        try expect(!TerminalProfileTabOpener.sameWindowAfterAddingTab(anchor: 32, added: 36, before: [14,32], after: [14,32,36]))
        try expect(!TerminalProfileTabOpener.sameWindowAfterAddingTab(anchor: 32, added: 36, before: [14,32], after: [32,36]))
        try expect(TerminalProfileTabOpener.sameWindowAfterAddingTab(anchor: 32, added: 36, before: [14,32], after: [36,45]), "An unrelated window can close or open during restore")
    }

    func testRestoreAllowsAliasesOnlyOutsideItsTarget() throws {
        let old = "/dev/ttys010", new = "/dev/ttys011"
        func fixture(duplicateNew: Bool) -> JSContext {
            let context = JSContext()!
            context.evaluateScript("""
            const old='/dev/ttys010',created='/dev/ttys011',unrelated='/dev/ttys099';
            const groups=[[unrelated],[unrelated],[old],[]];
            const tab=tty=>({tty:()=>tty}), windows={id:()=>[1,2,3,4],tabs:{tty:()=>groups}};
            windows.byId=id=>({id:()=>id,tabs:{whose:({tty})=>()=>groups[id-1].filter(v=>v===tty).map(tab)}});
            function Application(){return {running:()=>true,frontmost:()=>false,windows,
                doScript:()=>{groups[3].push(created);if(\(duplicateNew))groups[0].push(created);return tab(created);}};}
            """)
            return context
        }
        let create = try TerminalProfileLauncher.createWindowScript(profileEntry())
        for duplicate in [false,true] {
            let context = fixture(duplicateNew: duplicate)
            func receipt(_ script: String) throws -> [String: Any] {
                guard let result = context.evaluateScript(script)?.toString(), context.exception == nil,
                      let object = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] else {
                    throw AppError.message(context.exception?.toString() ?? "Missing Terminal fixture receipt")
                }
                return object
            }
            let prepare = try TerminalProfileTabOpener.prepareScript(anchorTTY: old, select: false)
            try expectEqual(try receipt(prepare)["windowID"] as? Int, 3)
            let opened = try receipt(create)
            if duplicate {
                try expect(opened["error"] as? String != nil)
                try expectEqual(opened["commandAttempted"] as? Bool, true)
            } else {
                try expectEqual(opened["tty"] as? String, new)
                try expectEqual(opened["windowID"] as? Int, 4)
            }
            let select = try TerminalProfileLauncher.selectionScript("/dev/ttys099")
            context.evaluateScript(select)
            try expect(context.exception?.toString().contains("선택할 탭") == true)
        }
    }

    func testTerminalProfileUncertainWindowDoesNotSplitSiblings() async throws {
        let restorer=TerminalProfileRestorer(),recorder=FreshProfileLaunchRecorder()
        let windows=[UUID(),UUID()]
        var entries=(0..<4).map {_ in profileEntry()}
        for index in entries.indices {entries[index].terminalTab = .init(window:windows[index/2],windowOrder:index/2,tabOrder:index%2)}
        let profile=TerminalSessionProfile(name:"two windows",entries:entries),selected=Set(entries.map(\.id)),first=entries[0]
        let result=try await restorer.restore(profile,selected:selected,active:[],directoryExists:{_ in true},launch:{entry,anchor in
            if entry.id==first.id {throw AppError.message("first window acknowledgement lost")}
            return try await recorder.launch(entry,anchor)
        })
        try expectEqual(result.map(\.phase),[.needsReview,.needsReview,.opened,.opened])
        var anchors=await recorder.anchors
        try expectEqual(anchors.count,2);try expectNil(anchors[0]);try expectEqual(anchors[1],"/dev/ttys980")
        let again=try await restorer.restore(profile,selected:selected,active:[],directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await recorder.launch($0,$1)})
        try expectEqual(again.map(\.phase),[.needsReview,.needsReview,.alreadyOpen,.alreadyOpen])
        try expectEqual(await recorder.anchors.count,2,"Retry cannot multiply an unconfirmed first window")
        let connected=try await restorer.restore(profile,selected:selected,active:[first],activeTerminalTTYs:[first.key:"/dev/ttys979"],directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await recorder.launch($0,$1)})
        try expectEqual(connected.map(\.phase),[.alreadyOpen,.opened,.alreadyOpen,.alreadyOpen])
        anchors=await recorder.anchors;try expectEqual(anchors.last!,"/dev/ttys979")
    }

    func testTerminalProfileUnconfirmedTabStopsOnlyItsWindow() async throws {
        let restorer=TerminalProfileRestorer(),recorder=FreshProfileLaunchRecorder()
        let window=UUID(),otherWindow=UUID()
        var entries=(0..<4).map {_ in profileEntry()}
        for index in entries.indices {entries[index].terminalTab = .init(window:index<3 ? window:otherWindow,windowOrder:index<3 ? 0:1,tabOrder:index<3 ? index:0)}
        let profile=TerminalSessionProfile(name:"tabs",entries:entries),failed=entries[1].id
        let results=try await restorer.restore(profile,selected:Set(entries.map(\.id)),active:[],directoryExists:{_ in true},launch:{entry,anchor in
            if entry.id==failed {throw RemoteHTTPError(409,"tab location unknown",diagnostics:["command_delivery":"not_started","tab_creation":"unknown"])}
            return try await recorder.launch(entry,anchor)
        })
        try expectEqual(results.map(\.phase),[.opened,.failed,.needsReview,.opened])
        try expectEqual(await recorder.anchors.count,2,"An unknown tab must not create more tabs or windows in that saved window")
        let retry=try await restorer.restore(profile,selected:Set(entries.map(\.id)),active:[],directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{try await recorder.launch($0,$1)})
        try expectEqual(retry.map(\.phase),[.alreadyOpen,.opened,.opened,.alreadyOpen])
        let anchors=await recorder.anchors
        try expectEqual(anchors[2],"/dev/ttys980");try expectEqual(anchors[3],"/dev/ttys982")
    }

    func testTerminalProfileCaptureBindsExactConversationsAndRejectsStalePID() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-capture-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let records=ProcessDiscovery.parse("""
        100501 1 profile1 100501 100501 Wed Oct 28 12:00:00 2026 /fixture/codex
        100502 1 profile2 100502 100502 Wed Oct 28 12:00:00 2026 /fixture/claude
        """)
        let sessions=records.map {record in AgentSession(id:record.key,agent:record.agent!,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:"/tmp/shared",terminal:.terminal)}
        let claudeID=UUID().uuidString.lowercased(),first=UUID().uuidString.lowercased(),second=UUID().uuidString.lowercased()
        let transport=CodexReplyTransport(prepare:{_,_ in throw AppError.message("unused")},send:{_,_ in throw AppError.message("never send")},queueHome:{_ in .init(executable:"",home:"/tmp/profile-codex-home",threadID:"")})
        let queue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in [.init(id:first,title:"첫 대화"),.init(id:second,title:"다른 대화")]})
        let registry:@Sendable ([ProcessRecord])->[ClaudeSessionRegistration] = {_ in [.init(processID:records[1].key,kind:"interactive",activity:.init(providerID:claudeID,status:"idle",changedAt:Date()))]}
        let layout:@Sendable ([String]) throws -> [TerminalProfileTabSnapshot] = {ttys in ttys.enumerated().map {.init(tty:$0.element,windowID:7,windowOrder:0,tabOrder:$0.offset,selected:$0.offset==1,settingsName:"Pro")}}
        let engine=try ApprovalEngine(paths:AppPaths(directory:directory),questionTransport:transport,claudeRegistryReader:registry,processReader:{records},codexQueue:queue,terminalProfileLayoutReader:layout)
        defer {engine.stop()};engine.updateDiscovery(sessions,records:records)
        let candidates=try await engine.terminalProfileCandidates()
        let codex=try unwrap(candidates.first {$0.entry.agent == "codex"}),claude=try unwrap(candidates.first {$0.entry.agent == "claude"})
        try expectEqual(codex.entry.conversationID,"");try expectEqual(codex.conversations.map(\.id),[first,second])
        try expectEqual(claude.entry.conversationID,claudeID)
        try expectEqual(try TerminalSessionProfile(name:"새 CLI",entries:[codex.entry]).validated().entries.first?.conversationID,"")
        try expect(!(try codex.entry.resumeCommand()).contains("'resume'"))
        var chosen=codex.entry;chosen.conversationID=second
        try expectEqual(try TerminalSessionProfile(name:"선택",entries:[chosen]).validated().entries[0].conversationID,second)
        let reader=ProfileReadFixture(records)
        let stale=try ApprovalEngine(paths:AppPaths(directory:directory.appendingPathComponent("stale")),questionTransport:transport,claudeRegistryReader:registry,processReader:{reader.read()},codexQueue:queue,terminalProfileLayoutReader:layout)
        defer {stale.stop()};stale.updateDiscovery(sessions,records:records)
        let unavailable = try await stale.terminalProfileCandidates()
        try expect(unavailable.count == records.count && unavailable.allSatisfy { $0.captureIssue != nil && !$0.entry.resumesConversation }, "Vanished or reused sources must remain visible as unconfirmed")
        try TerminalProfileNewWindow.requireTabBar(forPendingTabs:1,visible:{false})
        try TerminalProfileNewWindow.requireTabBar(forPendingTabs:3,visible:{true})
        do {
            try TerminalProfileNewWindow.requireTabBar(forPendingTabs:3,visible:{false})
            throw AppError.message("Hidden tab bar did not stop multi-tab creation")
        } catch { try expect(error.localizedDescription.contains("탭 막대 보기")) }

        let many = (0..<20).map { index in
            ProcessDiscovery.parse("\(101100+index) 1 profile\(index) \(101100+index) \(101100+index) Wed Oct 28 12:00:00 2026 /fixture/claude")[0]
        }
        let running = many.map { record in
            var row = AgentSession(id:record.key,agent:.claude,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:"/fixture",terminal:.terminal)
            row.providerID=UUID().uuidString;return row
        }
        let registrations = running.map { ClaudeSessionRegistration(processID:$0.id,kind:"interactive",activity:.init(providerID:$0.providerID!,status:"idle",changedAt:Date())) }
        let layoutReads = OSAllocatedUnfairLock(initialState:0)
        let partial = try ApprovalEngine(paths:.init(directory:directory.appendingPathComponent("partial")),claudeRegistryReader:{_ in registrations},
            processReader:{ layoutReads.withLock { $0 == 0 ? many : Array(many.dropLast()) } },
            profileExecutionSettingsReader:{_ in nil},terminalProfileLayoutReader:{ ttys in
                let first = layoutReads.withLock { count in count += 1; return count == 1 }
                if first { throw AppError.message("Original fixture tab closed during capture") }
                return try layout(ttys)
            })
        defer {partial.stop()}
        partial.updateDiscovery(running,records:many,claudeRegistrations:registrations)
        let captured = try await partial.terminalProfileSaveCandidates(readWindowLayout:true)
        try expectEqual(layoutReads.withLock { $0 },2)
        try expectEqual(captured.count,20)
        try expectEqual(captured.filter { $0.captureIssue == nil && $0.entry.resumesConversation }.count,19)
        try expect(captured.first(where:{$0.id==many.last?.key})?.captureIssue != nil)

    }

    func testTerminalProfileRestorationSkipsLayoutAndPickersAndSaveSharesLists() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-fast-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let records=ProcessDiscovery.parse("""
        100511 1 fast1 100511 100511 Wed Oct 28 12:00:00 2026 /fixture/codex
        100512 1 fast2 100512 100512 Wed Oct 28 12:00:00 2026 /fixture/codex
        100513 1 fast3 100513 100513 Wed Oct 28 12:00:00 2026 /fixture/codex
        100514 1 fast4 100514 100514 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        let sessions=records.map {record in AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:record.pid==100513 ? "/tmp/other":"/tmp/shared",terminal:.terminal)}
        let reads=ProfileConversationReads()
        let transport=CodexReplyTransport(prepare:{_,_ in throw AppError.message("unused")},send:{_,_ in throw AppError.message("never send")},queueHome:{session in .init(executable:"",home:session.pid==100514 ? "/tmp/other-home":"/tmp/profile-home",threadID:"")})
        let queue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in await reads.read()})
        let deniedLayout:@Sendable ([String]) throws -> [TerminalProfileTabSnapshot] = {_ in throw TerminalProfileAccessError.accessibilityDenied}
        let engine=try ApprovalEngine(paths:AppPaths(directory:directory),questionTransport:transport,processReader:{records},codexQueue:queue,terminalProfileLayoutReader:deniedLayout)
        defer {engine.stop()};engine.updateDiscovery(sessions,records:records)
        let active=try await engine.terminalProfileCandidates(includeLayout:false)
        try expectEqual(active.count,4);try expectEqual(await reads.lists,3,"Restoration resolves exact named identities once per home/folder without collecting native layout")
        try expect(active.allSatisfy {$0.entry.terminalTab==nil && $0.conversations.isEmpty && $0.tty != nil})
        try expectEqual(active.filter {$0.entry.providerHome=="/tmp/profile-home"}.count,3)
        try expectEqual(active.filter {$0.entry.providerHome=="/tmp/other-home"}.count,1,"Each live CLI must still resolve its own provider home")
        let save=try ApprovalEngine(paths:AppPaths(directory:directory.appendingPathComponent("save")),questionTransport:transport,processReader:{records},codexQueue:queue,terminalProfileLayoutReader:{ttys in ttys.enumerated().map {.init(tty:$0.element,windowID:1,windowOrder:0,tabOrder:$0.offset)}})
        defer {save.stop()};save.updateDiscovery(sessions,records:records)
        for expected in [6,9] {
            let candidates=try await save.terminalProfileCandidates()
            try expectEqual(await reads.lists,expected,"One list per provider home/folder, fresh for each capture")
            try expect(candidates.allSatisfy {$0.conversations.count==1 && $0.entry.conversationID.isEmpty && $0.entry.terminalTab != nil},"Shared picker results must never pick a conversation automatically")
        }
        let reader=ProfileReadFixture(records)
        let stale=try ApprovalEngine(paths:AppPaths(directory:directory.appendingPathComponent("stale-fast")),questionTransport:transport,processReader:{reader.read()},codexQueue:queue,terminalProfileLayoutReader:deniedLayout)
        defer {stale.stop()};stale.updateDiscovery(sessions,records:records)
        var rejected=false
        do {_ = try await stale.terminalProfileCandidates(includeLayout:false)} catch {rejected=true}
        try expect(rejected,"Restoration still rejects a source that changed during identity reads")
    }

    @MainActor func testSharedConversationReads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = (0..<12).map { index -> ProcessRecord in
            let pid = 105100 + index
            return ProcessDiscovery.parse("\(pid) 1 fast\(index) \(pid) \(pid) Wed Oct 28 12:00:00 2026 /fixture/codex")[0]
        }
        let sessions = records.map { record in
            AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started,
                         tty: "/dev/" + record.tty, cwd: "/fixture/project-\(record.pid % 6)", terminal: .terminal)
        }
        let counts = OSAllocatedUnfairLock(initialState: (calls: 0, running: 0, peak: 0))
        let transport = CodexReplyTransport(prepare: { _,_ in throw CancellationError() }, send: { _,_ in throw CancellationError() },
            queueHome: { _ in .init(executable: "", home: directory.path, threadID: "") })
        let queue = CodexQueueTransport(list: { _ in [] }, delete: { _,_ in .init(removed: []) }, conversations: { _,cwd in
            counts.withLock {
                $0.calls += 1
                $0.running += 1
                $0.peak = max($0.peak, $0.running)
            }
            defer { counts.withLock { $0.running -= 1 } }
            try await Task.sleep(for: .milliseconds(80))
            return [.init(id: UUID().uuidString.lowercased(), title: cwd)]
        })
        let engine = try ApprovalEngine(paths: .init(directory: directory), questionTransport: transport,
            processReader: { records }, codexQueue: queue, codexGroupReader: { _ in nil },
            codexGroupEnvironment: { _ in ["CODEX_HOME": directory.path] }, isolateByDefault: true)
        defer { engine.stop() }
        engine.updateDiscovery(sessions, records: records)
        let rows = try await engine.terminalProfileSaveCandidates(readWindowLayout: false)
        try expectEqual(rows.count, sessions.count)
        try expectEqual(counts.withLock { $0.calls }, 6)
        try expect((2...4).contains(counts.withLock { $0.peak }))
        for row in rows {
            try expectEqual(row.conversations.map(\.title), [row.entry.cwd])
            try expectEqual(row.entry.conversationID, "", "A shared folder must not bind one thread to two tabs")
        }
        let firstID = sessions[0].id, otherID = sessions[6].id
        async let first = engine.remoteCodexConversations(sessionID: firstID)
        async let other = engine.remoteCodexConversations(sessionID: otherID)
        let (a, b) = try await (first, other)
        try expectEqual(a.items.first?.id, b.items.first?.id)
        try expectEqual(a.sessionID, firstID)
        try expectEqual(b.sessionID, otherID)
        try expectEqual(counts.withLock { $0.calls }, 7)
        let next = try await engine.remoteCodexConversations(sessionID: firstID)
        try expect(next.items.first?.id != a.items.first?.id, "A finished lookup must not survive a conversation change")
        try expectEqual(counts.withLock { $0.calls }, 8)
    }

    func testCodexProfileNameBindingRequiresUniqueFullNamedConversation() throws {
        let id="00000000-0000-4000-8000-000000000001",name="대화 이름 · cafe\u{301}"
        let named=CodexQueueConversation(id:id,title:"abbreviated label",name:name)
        for prefix in ["","⠏ ","⠦ ","[ . ] Action Required | "] {
            let title=prefix+name+" | cafe\u{301}"
            try expectEqual(CodexProfileConversationBinding.match(title:title,cwd:"/tmp/cafe\u{301}",conversations:[named])?.id,id)
        }
        for title in [nil,"","⠦ 다른 대화 | café",name,"⠦ "+name+" | other",name+"\n | café"] as [String?] {
            try expectNil(CodexProfileConversationBinding.match(title:title,cwd:"/tmp/café",conversations:[named]))
        }
        let title="⠏ "+name+" | café"
        try expectEqual(CodexProfileConversationBinding.match(title:"[ ! ] Action Required | "+name+" | café",cwd:"/tmp/café",conversations:[named])?.id,id,"Permission attention titles retain the exact full conversation name")
        try expect(CodexProfileConversationBinding.match(title:title,cwd:"/tmp/café",conversations:[.init(id:id,title:name)])==nil,"A preview or sole folder candidate cannot become the current conversation")
        try expect(CodexProfileConversationBinding.match(title:title,cwd:"/tmp/café",conversations:[named,.init(id:UUID().uuidString,title:name,name:name)])==nil,"Duplicate full names remain an explicit choice")
        try expectNil(CodexProfileConversationBinding.match(title:title,cwd:"/tmp/café",conversations:[.init(id:"not-a-thread",title:name,name:name)]))
        let long=String(repeating:"긴 대화",count:60)
        try expectEqual(CodexProfileConversationBinding.match(title:long+" | project",cwd:"/tmp/project",conversations:[.init(id:id,title:String(long.prefix(180)),name:long)])?.id,id,"Use the complete server name, not the abbreviated picker label")
        let original=try JSONDecoder().decode(CodexQueueConversation.self,from:Data("{\"id\":\"\(id)\",\"title\":\"old\"}".utf8))
        try expect(original.name==nil,"Older queue payloads remain readable")
    }

    func testTerminalProfileAutomaticallySavesNamedDaemonConversationsAndResumesThem() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-named-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let records=ProcessDiscovery.parse("""
        100521 1 named1 100521 100521 Wed Oct 28 12:00:00 2026 /fixture/codex
        100522 1 named2 100522 100522 Wed Oct 28 12:00:00 2026 /fixture/codex
        100523 1 named3 100523 100523 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        let titles=["⠏ 첫 대화 | profile-project","[ . ] Action Required | 둘째 대화 | profile-project","제목 미확인"]
        let sessions=records.enumerated().map {index,record in
            var session=AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:"/tmp/profile-project",terminal:.terminal)
            session.terminalTitle=titles[index];session.customization = .init(title:"사용자 표시 이름 \(index)");return session
        }
        let first="00000000-0000-4000-8000-000000000001",second="00000000-0000-4000-8000-000000000002"
        let choices=[CodexQueueConversation(id:first,title:"첫 대화",name:"첫 대화"),.init(id:second,title:"둘째 대화",name:"둘째 대화")]
        let transport=CodexReplyTransport(prepare:{_,_ in throw AppError.message("unused")},send:{_,_ in throw AppError.message("never send")},queueHome:{_ in .init(executable:"",home:"/tmp/profile-home",threadID:"")})
        let queue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in choices})
        let engine=try ApprovalEngine(paths:AppPaths(directory:directory),questionTransport:transport,processReader:{records},codexQueue:queue,
            profileExecutionSettingsReader: { _ in .init(model:"gpt-6.1-sol",reasoningEffort:"xhigh",serviceTier:"ultrafast") },terminalProfileLayoutReader:{ttys in
            ttys.enumerated().map {index,tty in .init(tty:tty,windowID:77,windowOrder:0,tabOrder:index,customTitle:titles[records.firstIndex {$0.tty==String(tty.dropFirst(5))}!])}
        })
        defer {engine.stop()};engine.updateDiscovery(sessions,records:records)
        let captured=try await engine.terminalProfileCandidates()
        try expectEqual(captured.first {$0.id==records[0].key}?.entry.conversationID,first)
        try expectEqual(captured.first {$0.id==records[1].key}?.entry.conversationID,second)
        try expectEqual(captured.first {$0.id==records[2].key}?.entry.conversationID,"")
        try expectEqual(captured.first {$0.id==records[0].key}?.entry.executionSettings?.serviceTier,"ultrafast")
        try expectNil(captured.first {$0.id==records[2].key}?.entry.executionSettings)
        try expect(captured.filter {!$0.entry.conversationID.isEmpty}.allSatisfy {$0.detail==nil})
        let store=TerminalProfileStore(directory:directory.appendingPathComponent("saved")),profile=try store.save(.init(name:"대화까지 저장",entries:captured.map(\.entry)))
        let restored=try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(profile.id))),log=FreshProfileLaunchRecorder()
        let results=try await TerminalProfileRestorer().restore(restored,selected:Set(restored.entries.map(\.id)),active:[],directoryExists:{_ in true},launch:{try await log.launch($0,$1)})
        try expect(results.allSatisfy {$0.phase == .opened})
        let commands=await log.commands
        try expectEqual(commands.filter {$0.contains("'codex' 'resume'")}.count,2)
        for id in [first,second] {try expect(commands.contains {$0.contains("'resume' '"+id+"'")})}
        try expectEqual(commands.filter {!$0.contains("'resume'")}.count,1,"Unresolved/explicit fresh CLI entries retain their behavior")
    }

    func testTerminalProfileNamedConversationRejectsChangedNativeTitle() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-title-race-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let record=ProcessDiscovery.parse("100524 1 title1 100524 100524 Wed Oct 28 12:00:00 2026 /fixture/codex")[0]
        var session=AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/title1",cwd:"/tmp/project",terminal:.terminal)
        session.terminalTitle="⠏ 원래 대화 | project"
        let tty=session.tty
        let transport=CodexReplyTransport(prepare:{_,_ in throw AppError.message("unused")},send:{_,_ in throw AppError.message("never send")},queueHome:{_ in .init(executable:"",home:"/tmp/profile-home",threadID:"")})
        let queue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in [.init(id:"00000000-0000-4000-8000-000000000001",title:"원래 대화",name:"원래 대화")]})
        let engine=try ApprovalEngine(paths:AppPaths(directory:directory),questionTransport:transport,processReader:{[record]},codexQueue:queue,terminalProfileLayoutReader:{_ in [.init(tty:tty,windowID:77,windowOrder:0,tabOrder:0,customTitle:"⠦ 바뀐 대화 | project")]})
        defer {engine.stop()};engine.updateDiscovery([session],records:[record])
        let rows = try await engine.terminalProfileCandidates()
        try expect(rows.first?.captureIssue?.contains("바뀌었습니다") == true && rows.first?.entry.resumesConversation == false)

    }

    func testTerminalProfileFreshTabTitleRepairsStartupCaptureAndActiveDeduplication() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-startup-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let records=ProcessDiscovery.parse("""
        100531 1 startup1 100531 100531 Wed Oct 28 12:00:00 2026 /fixture/codex
        100532 1 startup2 100532 100532 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        let ids=["00000000-0000-4000-8000-000000000011","00000000-0000-4000-8000-000000000012"]
        let titles=["[ . ] Action Required | 첫 작업 | project","⠏ 둘째 작업 | project"]
        var sessions=records.enumerated().map {index, record in
            var session=AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/"+record.tty,cwd:"/tmp/project",terminal:.terminal)
            session.terminalTitle=titles[(index + 1) % titles.count];return session
        }
        let transport=CodexReplyTransport(prepare:{_,_ in throw AppError.message("unused")},send:{_,_ in throw AppError.message("No input during profile capture")},queueHome:{_ in .init(executable:"",home:"/tmp/profile-home",threadID:"")})
        let queue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in [
            .init(id:ids[0],title:"첫 작업",name:"첫 작업"),.init(id:ids[1],title:"둘째 작업",name:"둘째 작업")
        ]})
        let engine=try ApprovalEngine(paths:AppPaths(directory:directory),questionTransport:transport,processReader:{records},codexQueue:queue,terminalProfileLayoutReader:{ttys in
            ttys.map {tty in let index=records.firstIndex {$0.tty==String(tty.dropFirst(5))}!;return .init(tty:tty,windowID:77,windowOrder:0,tabOrder:index,selected:index==1,customTitle:titles[index])}
        })
        defer {engine.stop()};engine.updateDiscovery(sessions,records:records)
        let captured=try await engine.terminalProfileCandidates()
        try expectEqual(Set(captured.map(\.entry.conversationID)),Set(ids),"Fresh native tab titles resolve conversations while the polling snapshot still has startup titles")
        try expect(captured.allSatisfy {$0.detail?.contains("일부 실행 설정") == true},"Verified conversation identity remains usable even when execution settings are unavailable")
        let store=TerminalProfileStore(directory:directory.appendingPathComponent("saved"))
        let saved=try store.save(try TerminalSessionProfile(name:"업무",entries:captured.map(\.entry)).validatedForSaving(newCLIIDs:[]))
        let profile=try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(saved.id)))
        let log=FreshProfileLaunchRecorder()
        _ = try await TerminalProfileRestorer().restore(profile,selected:Set(profile.entries.map(\.id)),active:[],directoryExists:{_ in true},launch:{try await log.launch($0,$1)})
        for id in ids {try expect(await log.commands.contains {$0.contains("'resume' '"+id+"'")})}
        for index in sessions.indices { sessions[index].terminalTitle = titles[(index + 1) % titles.count] }
        var adapter = ScreenHostAdapter(screens: { _ in .init() }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
        let freshTitles = Dictionary(uniqueKeysWithValues: zip(sessions.map(\.tty), titles))
        adapter.profileTitles = { ttys in freshTitles.filter { ttys.contains($0.key) } }
        let activeEngine=try ApprovalEngine(paths:AppPaths(directory:directory.appendingPathComponent("active")),questionTransport:transport,processReader:{records},screenAdapters:[.terminal:adapter],codexQueue:queue)
        defer {activeEngine.stop()};activeEngine.updateDiscovery(sessions,records:records)
        await activeEngine.connectScreenHost(.terminal)
        let active=try await activeEngine.terminalProfileCandidates(includeLayout:false)
        for (index, session) in sessions.enumerated() {
            try expectEqual(active.first { $0.tty == session.tty }?.entry.conversationID, ids[index], "Restore must read the title of the original tab, even when polling kept another title")
        }
        try expectEqual(Set(active.map(\.entry.conversationID)),Set(ids),"Restore preflight identifies named conversations, not just their home")
        let skipped=try await TerminalProfileRestorer().restore(profile,selected:Set(profile.entries.map(\.id)),active:active.map(\.entry),activeTerminalTTYs:Dictionary(uniqueKeysWithValues:active.map {($0.entry.key,$0.tty!)}),directoryExists:{_ in true},launch:{_,_ in throw AppError.message("An already running conversation must not launch")})
        try expect(skipped.allSatisfy {$0.phase == .alreadyOpen})
    }

    func testProfileLayoutIgnoresHistoricalApprovalRouteAndActivityDecoration() async throws {
        final class Tab: @unchecked Sendable {
            let lock = NSLock()
            var reads = 0
            func layout(_ tty: String, renamed: Bool) -> [TerminalProfileTabSnapshot] {
                lock.withLock {
                    reads += 1
                    let title = reads.isMultiple(of:2) ? (renamed ? "다른 작업 | project" : "[ ! ] Action Required | 진행 중 | project") : "⠋ 진행 중 | project"
                    return [.init(tty:tty,windowID:77,windowOrder:0,tabOrder:0,customTitle:title)]
                }
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let current = UUID().uuidString.lowercased(), previous = UUID().uuidString.lowercased(), home = "/fixture/home"
        let record = ProcessDiscovery.parse("100851 1 profile1 100851 100851 Wed Oct 28 12:00:00 2026 /fixture/codex")[0]
        var session = AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/profile1",cwd:"/tmp/project",terminal:.terminal)
        session.codexApprovalBinding = .init(threadID:previous,title:"지난 승인 대화")
        session.terminalTitle = "캐시된 제목"
        let reply = CodexReplyTransport(prepare:{_,_ in throw CancellationError()},send:{_,_ in throw CancellationError()},
                                       queueHome:{_ in .init(executable:"",home:home,threadID:"")})
        let queue = CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in
            [.init(id:current,title:"진행 중",name:"진행 중"),.init(id:previous,title:"지난 승인 대화",name:"지난 승인 대화")]
        })
        for scenario in ["live","approvalOnly","renamed","conflict"] {
            let tab = Tab()
            let engine = try ApprovalEngine(paths:.init(directory:root.appendingPathComponent(scenario)),
                questionTransport:reply,processReader:{[record]},codexQueue:queue,codexGroupReader:{_ in
                    if scenario == "approvalOnly" { return nil }
                    return .init(threadID:scenario == "conflict" ? previous : current,database:home+"/state_5.sqlite")
                },profileExecutionSettingsReader:{row in row.conversationID == current ? .init(reasoningEffort:"high") : nil},
                terminalProfileLayoutReader:{ttys in tab.layout(ttys[0],renamed:scenario == "renamed")})
            defer { engine.stop() }
            engine.updateDiscovery([session],records:[record])
            let captured = try await engine.terminalProfileSaveCandidates(readWindowLayout:true)
            try expectEqual(tab.lock.withLock { tab.reads },1)
            if scenario == "conflict" {
                try expect(captured.first?.captureIssue?.contains("다릅니다") == true && captured.first?.entry.resumesConversation == false)
                continue
            }
            try expectEqual(captured.first?.entry.conversationID,current)
            if scenario == "renamed" { continue }
            let fresh = try await engine.terminalProfileSaveCandidates(readWindowLayout:true,sessionIDs:[session.id],savedEntries:captured.map(\.entry))
            try expectEqual(fresh.first?.entry.conversationID,current)
            try expectEqual(fresh.first?.entry.executionSettings?.reasoningEffort,"high")
            try expectEqual(engine.snapshot.sessions.first?.codexApprovalBinding?.threadID,previous)

        }
    }

    func testSavedProfileSlotUsesCurrentConversationAndSettings() async throws {
        final class Inventory: @unchecked Sendable {
            let lock = NSLock()
            var reads = 0
            let moves: Bool
            init(moves: Bool) { self.moves = moves }
            func read(_ ttys: [String]) -> [TerminalProfileTabSnapshot] {
                lock.withLock {
                    reads += 1
                    return ttys.sorted().enumerated().map { index, tty in
                        .init(tty: tty, windowID: UInt32(70 + index), windowOrder: index,
                              tabOrder: moves && reads > 1 ? 1 : 0, customTitle: "현재 작업 | project")
                    }
                }
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let records = ProcessDiscovery.parse("""
        100541 1 slot1 100541 100541 Wed Oct 28 12:00:00 2026 /fixture/codex
        100542 1 slot2 100542 100542 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        let home = "/fixture/profile-home", thread = UUID().uuidString.lowercased()
        let sessions = records.map { AgentSession(id:$0.key,agent:.codex,pid:$0.pid,started:$0.started,
            tty:"/dev/"+$0.tty,cwd:"/tmp/project",terminal:.terminal) }
        let saved = TerminalProfileEntry(title:"이전 작업",agent:"codex",cwd:"/tmp/project",conversationID:UUID().uuidString,
            providerHome:home,host:.terminal,terminalTab:.init(window:UUID(),windowOrder:1,tabOrder:0,customTitle:"이전 작업 | project"))
        for scenario in ["stable","moved","ambiguous","wrongSlot"] {
            let inventory = Inventory(moves:scenario == "moved")
            let reply = CodexReplyTransport(prepare:{_,_ in throw CancellationError()},send:{_,_ in throw CancellationError()},
                queueHome:{_ in .init(executable:"",home:home,threadID:"")})
            let queue = CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in
                var items = [CodexQueueConversation(id:thread,title:"현재 작업",name:"현재 작업")]
                if scenario == "ambiguous" { items.append(.init(id:UUID().uuidString,title:"현재 작업",name:"현재 작업")) }
                return items
            })
            let engine = try ApprovalEngine(paths:.init(directory:directory.appendingPathComponent(scenario)),questionTransport:reply,
                processReader:{records},codexQueue:queue,codexGroupReader:{_ in nil},codexGroupEnvironment:{_ in ["CODEX_HOME":home]},
                profileExecutionSettingsReader:{row in row.conversationID == thread ? .init(model:"fixture",reasoningEffort:"high") : nil},
                terminalProfileLayoutReader:{inventory.read($0)})
            defer { engine.stop() }
            engine.updateDiscovery(sessions,records:records)
            let selected = scenario == "wrongSlot" ? records[0].key : records[1].key
            let rows = try await engine.terminalProfileSaveCandidates(readWindowLayout:false,sessionIDs:[selected],savedEntries:[saved])
            try expectEqual(inventory.lock.withLock { inventory.reads },1)
            let candidate = try unwrap(rows.first)
            if scenario == "stable" || scenario == "moved" {
                try expectEqual(candidate.entry.conversationID,thread)
                try expectEqual(candidate.entry.executionSettings?.reasoningEffort,"high")
                try expectEqual(candidate.entry.terminalTab?.window,saved.terminalTab?.window)
                try expectEqual(candidate.entry.terminalTab?.customTitle,"현재 작업 | project")
            } else {
                try expectEqual(candidate.entry.conversationID,"")
                try expectNil(candidate.entry.executionSettings)
            }
        }
    }

    func testProfilePickerRecoversSavedRootsAfterListFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(dir.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try expectEqual(sqlite3_exec(db, "CREATE TABLE threads(id TEXT,cwd TEXT,source TEXT,name TEXT,title TEXT,updated_at INTEGER,archived INTEGER,attached_thread_parent_id TEXT)",nil,nil,nil), SQLITE_OK)
        let wanted = UUID().uuidString.lowercased()
        let rows = [(wanted,"/project","cli",0,"NULL"), (UUID().uuidString,"/project","cli",1,"NULL"),
                    (UUID().uuidString,"/other","cli",0,"NULL"), (UUID().uuidString,"/project","exec",0,"NULL"),
                    (UUID().uuidString,"/project","cli",0,"'parent'")]
        for (id,cwd,source,archived,parent) in rows {
            try expectEqual(sqlite3_exec(db,"INSERT INTO threads VALUES('\(id)','\(cwd)','\(source)',NULL,'Saved thread',1,\(archived),\(parent))",nil,nil,nil),SQLITE_OK)
        }
        let records = ProcessDiscovery.parse("""
        970101 1 test1 1 1 Wed Oct 28 12:00:00 2026 /fixture/codex
        970102 1 test2 1 1 Wed Oct 28 12:00:00 2026 /fixture/codex
        """)
        let counter = ProfileConversationReads()
        let queue = CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},conversations:{_,_ in
            _ = await counter.read()
            throw AppError.message("fixture server unavailable")
        })
        let reply = CodexReplyTransport(prepare:{_,_ in throw CancellationError()},send:{_,_ in throw CancellationError()},
                                       queueHome:{_ in .init(executable:"",home:dir.path,threadID:"")})
        let paths = AppPaths(directory:dir)
        try paths.prepare()
        try AuditStore(path: paths.database).set("terminalEnabled", "true")
        let adapter = ScreenHostAdapter(screens:{ _ in throw AppError.message("No screen needed while opening editor") },
            approve:{_,_,_ in .missingTarget}, reveal:{_ in nil})
        let engine = try ApprovalEngine(paths:paths,questionTransport:reply,processReader:{records},
            screenAdapters:[.terminal:adapter],codexQueue:queue,codexGroupReader:{_ in nil},
            codexGroupEnvironment:{_ in ["CODEX_HOME":dir.path]},terminalProfileLayoutReader:{ ttys in
                ttys.sorted().enumerated().map { n, tty in .init(tty:tty,windowID:42,windowOrder:0,tabOrder:n,customTitle:"Fixture") }
            })
        defer { engine.stop() }
        engine.updateDiscovery(records.map { AgentSession(id:$0.key,agent:.codex,pid:$0.pid,started:$0.started,tty:"/dev/"+$0.tty,cwd:"/project",terminal:.terminal) },records:records)
        let saved = TerminalProfileEntry(title:"Fixture",agent:"codex",cwd:"/project",conversationID:UUID().uuidString,
            providerHome:dir.path,host:.terminal,terminalTab:.init(window:UUID(),windowOrder:0,tabOrder:0,customTitle:"Fixture"))
        let candidates = try await engine.terminalProfileSaveCandidates(readWindowLayout:false,savedEntries:[saved])
        try expectEqual(candidates.count,2)
        let expectedTTYs: Set<String> = ["/dev/test1", "/dev/test2"]
        try expectEqual(Set(candidates.filter(\.pendingConversationLookup).compactMap(\.tty)), expectedTTYs)
        try expectEqual(await counter.lists,1)
        for candidate in candidates {
            try expectEqual(candidate.conversations.map(\.id),[wanted])
            try expectEqual(candidate.conversations.first?.title,"Saved thread")
            try expectEqual(candidate.entry.conversationID,"", "History alone must not bind the tab")
        }
        for readLayout in [true, false] {
            let fresh = try await engine.terminalProfileSaveCandidates(readWindowLayout: readLayout)
            try expectEqual(Set(fresh.filter(\.pendingConversationLookup).compactMap(\.tty)), expectedTTYs)
            if readLayout {
                try expectEqual(fresh.map { $0.entry.terminalTab?.tabOrder }, [0, 1])
                try expectEqual(fresh.map { $0.entry.terminalTab?.windowOrder }, [0, 0])
            }
        }
    }

    func testProfileSaveResolvesOriginalTabsWithoutWindowLayout() async throws {
        final class Titles: @unchecked Sendable {
            let lock = NSLock()
            var reads: [[String]] = []
            var switchTitle = false
            func read(_ ttys: [String]) -> [String: String] {
                lock.withLock {
                    reads.append(ttys)
                    return Dictionary(uniqueKeysWithValues: ttys.map { tty in
                        let first = tty == "/dev/named1" && !switchTitle
                        return (tty, (first ? "First" : ["/dev/named1", "/dev/named2", "/dev/named4"].contains(tty) ? "Second" : "Duplicate") + " | project")
                    })
                }
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory)
        try paths.prepare()
        try AuditStore(path: paths.database).set("terminalEnabled", "true")
        let names = ["First", "Second", "Duplicate", "Duplicate"]
        let choices = names.map { CodexQueueConversation(id: UUID().uuidString.lowercased(), title: $0, name: $0) }
        let expiredThread = UUID().uuidString.lowercased()
        let records = ProcessDiscovery.parse((1...4).map { "98770\($0) 1 named\($0) 1 1 Wed Oct 28 12:00:00 2026 /fixture/codex" }.joined(separator: "\n"))
        let sessions = records.map { record in
            var s = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started, tty: "/dev/" + record.tty, cwd: "/tmp/project", terminal: .terminal)
            s.terminalTitle = "Old | project"
            if record.tty == "named2" { s.codexApprovalBinding = .init(threadID: expiredThread, title: "Ended") }
            if record.tty == "named4" { s.codexApprovalBinding = .init(threadID: choices[0].id, title: "First") }
            return s
        }
        let titles = Titles()
        var adapter = ScreenHostAdapter(screens: { _ in throw AppError.message("Unexpected screen read") }, approve: { _,_,_ in .missingTarget }, reveal: { _ in nil })
        adapter.profileTitles = { titles.read($0) }
        let reply = CodexReplyTransport(prepare: { _,_ in throw AppError.message("Unexpected input") }, send: { _,_ in throw AppError.message("Unexpected input") },
            queueHome: { _ in .init(executable: "", home: directory.path, threadID: "") })
        let queue = CodexQueueTransport(list: { _ in [] }, delete: { _,_ in .init(removed: []) }, conversations: { _,_ in choices },
            validate: { _,_ in throw AppError.message("Earlier approval binding could not be validated") })
        let engine = try ApprovalEngine(paths: paths, questionTransport: reply, processReader: { records }, screenAdapters: [.terminal: adapter], codexQueue: queue,
            codexGroupReader: { _ in nil }, codexGroupEnvironment: { _ in ["CODEX_HOME":directory.path] },
            terminalProfileLayoutReader: { _ in throw AppError.message("Unexpected window layout") })
        defer { engine.stop() }
        engine.updateDiscovery(sessions, records: records)
        let draft = try await engine.terminalProfileSaveCandidates(readWindowLayout: false)
        try expectEqual(draft.first { $0.tty == "/dev/named1" }?.entry.conversationID, choices[0].id)
        try expectEqual(draft.first { $0.tty == "/dev/named2" }?.entry.conversationID, choices[1].id)
        try expectEqual(draft.first { $0.tty == "/dev/named3" }?.entry.conversationID, "")
        try expectEqual(draft.first { $0.tty == "/dev/named4" }?.entry.conversationID, "")
        let selected: Set<String> = [records[0].key]
        let fresh = try await engine.terminalProfileSaveCandidates(readWindowLayout: false, sessionIDs: selected)
        let profile = try TerminalSessionProfile(name: "Saved", entries: fresh.map(\.entry)).validatedForSaving(newCLIIDs: [])
        let store = TerminalProfileStore(directory: directory.appendingPathComponent("profiles"))
        let saved = try store.save(profile)
        try expectEqual(try TerminalProfileStore.decode(TerminalProfileStore.read(store.file(saved.id))).entries.first?.conversationID, choices[0].id)
        try expectEqual(titles.lock.withLock { titles.reads }, [["/dev/named1","/dev/named2","/dev/named3","/dev/named4"],["/dev/named1"]])
        titles.lock.withLock { titles.switchTitle = true }
        let switched = try await engine.terminalProfileSaveCandidates(readWindowLayout: false, sessionIDs: selected)
        try expectEqual(switched.first?.entry.conversationID, choices[1].id)
        try expectEqual(saved.entries.first?.conversationID, choices[0].id)
        var manual = try unwrap(draft.first { $0.id == records[0].key })
        manual.entry.conversationID = ""
        let resolved = try await engine.resolveProfileConversation(manual)
        try expectEqual(resolved.entry.conversationID, choices[1].id, "Manual lookup uses the current TTY title even if the screen cannot be read")
    }

    func testTerminalProfileSavingRequiresExplicitNewCLISelection() throws {
        var missing=profileEntry();missing.conversationID=""
        let known=profileEntry(),profile=TerminalSessionProfile(name:"업무",entries:[known,missing])
        try expectThrows(try profile.validatedForSaving(newCLIIDs:[]))
        let saved=try profile.validatedForSaving(newCLIIDs:[missing.id])
        try expectEqual(saved.entries[0].conversationID,known.conversationID)
        try expectEqual(saved.entries[1].conversationID,"")
        try expectEqual(try TerminalProfileStore.decode(TerminalProfileStore.encode(saved)).entries,saved.entries,"Legacy fresh CLI metadata still round-trips")
        let fresh=try TerminalSessionProfile(name:"명시적 새 작업",entries:[known]).validatedForSaving(newCLIIDs:[known.id])
        try expectEqual(fresh.entries[0].conversationID,"")
        try expect(!fresh.entries[0].resumeCommand().contains("'resume'"))
        try expectThrows(try profile.validatedForSaving(newCLIIDs:[UUID()]))
    }

    func testTerminalProfileCaptureUsesValidatedExplicitBindingAndPreservesFailures() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("aa-profile-explicit-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let record=ProcessDiscovery.parse("100533 1 explicit1 100533 100533 Wed Oct 28 12:00:00 2026 /fixture/codex")[0]
        var session=AgentSession(id:record.key,agent:.codex,pid:record.pid,started:record.started,tty:"/dev/explicit1",cwd:"/tmp/project",terminal:.terminal)
        let thread="00000000-0000-4000-8000-000000000013"
        session.codexApprovalBinding = .init(threadID:thread,title:"명시적 연결")
        let transport=CodexReplyTransport(prepare:{_,_ in throw AppError.message("unused")},send:{_,_ in throw AppError.message("never send")},queueHome:{_ in .init(executable:"",home:"/tmp/profile-home",threadID:"")})
        let queue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},validate:{target,cwd in
            try expectEqual(target.threadID,thread);try expectEqual(cwd,"/tmp/project")
        })
        let engine=try ApprovalEngine(paths:AppPaths(directory:directory),questionTransport:transport,processReader:{[record]},codexQueue:queue)
        defer {engine.stop()};engine.updateDiscovery([session],records:[record])
        try expectEqual(try await engine.terminalProfileCandidates(includeLayout:false).first?.entry.conversationID,thread)
        let deniedQueue=CodexQueueTransport(list:{_ in []},delete:{_,_ in .init(removed:[])},validate:{_,_ in throw AppError.message("선택한 대화가 바뀌었습니다")})
        let denied=try ApprovalEngine(paths:AppPaths(directory:directory.appendingPathComponent("denied")),questionTransport:transport,processReader:{[record]},codexQueue:deniedQueue)
        defer {denied.stop()};denied.updateDiscovery([session],records:[record])
        let candidates=try await denied.terminalProfileCandidates(includeLayout:false)
        try expectEqual(candidates.first?.entry.conversationID,"")
        try expect(candidates.first?.detail?.contains("선택한 대화가 바뀌었습니다")==true,"Identity lookup errors must not be swallowed into generic new CLI instructions")
    }

    func testHardWrappedPermissionFooterRetainsWholeDialogAndRejections() throws {
        let heading="Approve app tool call?\n› 1. Allow once\n  2. Cancel\n",hint="Press enter to confirm or esc to cancel"
        let ordinary=try unwrap(PromptDetector.detect(heading+hint,agent:.codex))
        for width in 2...16 {
            let chars=Array(hint),wrapped=stride(from:0,to:chars.count,by:width).map {String(chars[$0..<min(chars.count,$0+width)])}.joined(separator:"\n")
            let screen=heading+wrapped
            for raw in [screen,String(NSString(string:screen))] {
                let prompt=try unwrap(PromptDetector.detect(raw,agent:.codex))
                try expectEqual(prompt.dialog,screen);try expectEqual(prompt.requestIdentity,ordinary.requestIdentity)
                try expectNil(PromptDetector.detect(raw+"\n› New instruction",agent:.codex))
                try expectNil(PromptDetector.detect(raw+"\nSomething else",agent:.codex))
                try expectNil(PromptDetector.detect("```\n"+raw+"\n```",agent:.codex))
            }
        }
        for bad in ["Pre\nss enter to confir","Enter to confirm deletion","Press enter to confirm\nrun the command","Press enter to confirm or esc to cancel\n› ask again"] {
            try expectNil(PromptDetector.detect(heading+bad,agent:.codex))
        }
    }
}

extension ApprovalTests {
    func testProfileSettlingDeliveryAndCLIConfirmation() async throws {
        let windows = UUID(), effects = ProfileLaunchEffects()
        var entries = (0..<3).map { _ in profileEntry("claude") }
        for i in entries.indices { entries[i].terminalTab = .init(window: windows,windowOrder: 0,tabOrder: i) }
        let failed = entries[1].id, devices = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, "/dev/ttys98" + String($0.offset)) })
        let restorer = TerminalProfileRestorer(terminalProcess: { nil })
        let all = Set(entries.map(\.id)), profile = TerminalSessionProfile(name:"Slow shells",entries:entries)
        let results = try await restorer.restore(profile,selected:all,active:[],directoryExists:{ _ in true },launch:{ entry, _ in
            var now = 0.0, submissions = 0
            try TerminalProfileLaunchObservation.sendWhenReady(clock:{now},pause:{now += $0},shellReady:{now >= 10}) {
                submissions += 1
                return true
            }
            try expectEqual(now,10,"A ten-second shell initialization must fit for every tab")
            try expectEqual(submissions,1,"No Apple event is needed while the foreground startup job runs")
            guard let tty = devices[entry.id] else { throw AppError.message("Missing fixture tty") }
            if entry.id == failed { throw TerminalProfileLaunchFailure(.notSent,.located(tty),"Fixture command not sent") }
            effects.record(tty)
            return tty
        })
        try expectEqual(results.map(\.phase),[.opened,.failed,.opened])
        try expectEqual(effects.calls,["/dev/ttys980","/dev/ttys982"])
        let uncertainInput = TerminalProfileRestorer(terminalProcess:{ nil })
        let uncertainAttempts = ProfileLaunchEffects()
        for _ in 0..<2 {
            let rows = try await uncertainInput.restore(profile,selected:all,active:[],directoryExists:{_ in true},terminalIsOpen:{_ in true},launch:{entry,_ in
                let tty = devices[entry.id]!
                uncertainAttempts.record(tty)
                if entry.id == failed { throw TerminalProfileLaunchFailure(.uncertain,.located(tty),"Lost acknowledgement") }
                return tty
            })
            try expectEqual(Array(rows.map(\.phase).suffix(2)), [.needsReview,.needsReview])
        }
        try expectEqual(uncertainAttempts.calls,["/dev/ttys980","/dev/ttys981"],"A known tty does not make an uncertain command replayable")
        let owner = OSAllocatedUnfairLock<TerminalProcessIdentity?>(initialState:nil)
        let unconfirmed = TerminalProfileRestorer(terminalProcess: { owner.withLock { $0 } })
        let creation = ProfileLaunchEffects()
        for _ in 0..<2 {
            let uncertain = try await unconfirmed.restore(profile,selected:all,active:[],directoryExists:{_ in true},launch:{_,_ in
                creation.record("new-window")
                owner.withLock { $0 = .init(pid:7,startedSeconds:100,startedMicroseconds:0) }
                throw TerminalProfileLaunchFailure(.notSent,.unconfirmedWindow,"No reply after the window was created")
            })
            try expectEqual(uncertain.map(\.phase), [.needsReview,.needsReview,.needsReview])
        }
        try expectEqual(creation.calls,["new-window"], "An unacknowledged new-window action cannot be repeated on a second Restore click")
        owner.withLock { $0 = .init(pid:7,startedSeconds:200,startedMicroseconds:0) }
        let restarted = try await unconfirmed.restore(profile,selected:all,active:[],directoryExists:{ _ in true },launch:{entry,_ in devices[entry.id]!})
        try expectEqual(restarted.map(\.phase),[.opened,.opened,.opened],"A complete Terminal restart resolves the previously unconfirmed window")
        let gateEntered=DispatchSemaphore(value:0), releaseGate=DispatchSemaphore(value:0)
        let holder=Task.detached {
            try AutomationIPC.shared.runInput(host:"Terminal",budget:3) {
                gateEntered.signal()
                _ = releaseGate.wait(timeout:.now()+2)
            }
        }
        try expect(gateEntered.wait(timeout:.now()+2) == .success)
        let cancelledEntry=entries[0]
        let beforeDispatch=Task.detached { try await TerminalProfileLauncher.launch(cancelledEntry,execute:{_,_ in
            creation.record("unexpected-dispatch");return "{}"
        }) }
        try await Task.sleep(for:.milliseconds(150))
        beforeDispatch.cancel()
        do { _ = try await beforeDispatch.value; throw AppError.message("Cancelled launch unexpectedly completed") }
        catch let failure as TerminalProfileLaunchFailure { try expectEqual(failure.tab,.unchanged) }
        releaseGate.signal()
        try await holder.value
        try expectEqual(creation.calls,["new-window"])
        do {
            _ = try await TerminalProfileLauncher.launch(cancelledEntry,execute:{_,_ in throw CancellationError()})
            throw AppError.message("Missing window acknowledgement")
        } catch let failure as TerminalProfileLaunchFailure { try expectEqual(failure.tab,.unconfirmedWindow) }
        var now = 0.0, probes = 0
        do {
            try TerminalProfileLaunchObservation.sendWhenReady(clock:{now},pause:{now += $0},shellReady:{true},submit:{probes += 1; return false})
            throw AppError.message("Unexpected submission")
        } catch { try expect(now >= 30 && probes <= 18,"Unready prompts must have a bounded Apple-event budget") }
        let records=ProcessDiscovery.parse("123 1 ttys980 123 123 Sun Nov 29 20:00:00 2026 claude\n121 1 ttys980 121 121 Sun Nov 29 19:00:00 2026 /bin/zsh")
        now=0
        try TerminalProfileLaunchObservation.confirmCLI(entries[0],tty:"/dev/ttys980",timeout:3,clock:{now},pause:{now += $0},records:{_ in [records[0]]})
        try expect(now >= 1.5)
        now=0
        var exited=false
        do {
            try TerminalProfileLaunchObservation.confirmCLI(entries[0],tty:"/dev/ttys980",timeout:3,clock:{now},pause:{now += $0},records:{_ in [records[now < 0.5 ? 0 : 1]]})
        } catch { exited=true }
        try expect(exited && now < 1.5,"An invalid conversation that exits immediately must not count as running")
    }
}
