import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {
    public func setCodexAccountTransitionEnabled(_ enabled: Bool) throws {
        guard !codexAccountTransitionBusy else { throw AppError.message("진행 중인 계정 확인·전환 결과를 기다려주세요.") }
        if !enabled {
            for home in codexAccountTransitionStates.keys where codexAccountTransitionStates[home]?.held == true {
                try cancelCodexAccountTransition(home: home)
            }
        }
        try persistCodexAccountTransitionEnabled(enabled)
    }
    private func persistCodexAccountTransitionEnabled(_ enabled:Bool) throws {
        try store.set("codexAccountTransitionEnabled", enabled ? "true" : "false")
        codexAccountTransitionEnabled = enabled
        if enabled, pollTask != nil { startCodexAccountTransitionPolling() }
    }
    public func codexLoginTargets() async throws -> [CodexAccountTransitionTarget] {
        let reader = codexAccountProcessReader
        let records = try await Task.detached(priority: .userInitiated) { try reader() }.value
        try Task.checkCancellation()
        return try await codexAccountTargetReader(records)
    }
    func validateCodexLoginHome(_ home:String)throws {
        try codexLoginGroupStore.validate(home:home)
        try codexIndependentLoginStore.validate(home:home)
    }
    public func codexIndependentLogins() async throws->[CodexIndependentLogin] {
        let store=codexIndependentLoginStore
        return try await Task.detached(priority:.utility){try store.list()}.value
    }
    public func createCodexIndependentLogin(name:String,dedicatedServer:Bool=false) async throws->CodexIndependentLogin {
        guard !remoteInputStopped else{throw AppError.message("앱이 종료 중입니다.")}
        let store=codexIndependentLoginStore
        let home=try await Task.detached(priority:.utility){try store.create(name:name,dedicatedServer:dedicatedServer)}.value
        objectWillChange.send()
        return home
    }
    public func copyCodexLoginToIndependentHome(sessionID:String,independentID:UUID) async throws {
        guard !remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else {
            throw AppError.message("진행 중인 로그인·전환을 마친 뒤 독립 로그인을 준비해주세요.")
        }
        let epoch=codexAccountTransitionEpoch
        codexAccountTransitionBusy=true
        defer{if epoch==codexAccountTransitionEpoch{codexAccountTransitionBusy=false}}
        let source=try await codexSessionAccount(sessionID:sessionID)
        let saved=try await inspectCodexAccount(home:source.target.home)
        guard saved.comparison == .same,source.identity.authenticated,
              let destination=try await codexIndependentLogins().first(where:{$0.id==independentID}) else {
            throw AppError.message("현재 그룹의 저장된 로그인과 독립 홈을 확인해주세요.")
        }
        let sourceHome=source.target.home,targetHome=destination.home
        try await Task.detached(priority:.utility) {
            let credential=try CodexCredentialFile.capture(home:sourceHome)
            try credential.copyConfigurationForIndependentLogin(to:targetHome)
            try credential.copyForIndependentLogin(to:targetHome)
        }.value
        if destination.usesDedicatedServer {
            try await Task.detached(priority:.utility) {
                guard let cli=try CodexOfficialExecutable.resolve(home:targetHome,userHome:NSHomeDirectory(),executable:source.target.executable),
                      try cli.run(["features","enable","daemon_auto_start"]).status==0 else{throw AppError.message("전용 로그인 서버의 시작 설정을 적용하지 못했습니다.")}
            }.value
        }else{try await disableIndependentDaemonAutoStart(home:targetHome,executable:source.target.executable)}
        let fresh=try await codexSessionAccount(sessionID:sessionID)
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped,
              fresh.target==source.target,fresh.identity==source.identity,fresh.serverPID==source.serverPID else {
            throw AppError.message("로그인 준비 중 원래 그룹의 계정이 바뀌었습니다. 독립 홈의 계정을 다시 확인해주세요.")
        }
    }
    private func disableIndependentDaemonAutoStart(home:String,executable:String) async throws {
        try await Task.detached(priority:.utility) {
            guard let cli=try CodexOfficialExecutable.resolve(home:home,userHome:NSHomeDirectory(),executable:executable),
                  try cli.run(["features","disable","daemon_auto_start"]).status==0 else {
                throw AppError.message("독립 홈의 자동 서버 연결을 끄지 못했습니다. 실행하지 않고 설정을 유지합니다.")
            }
        }.value
    }
    /// Reads only the selected execution; no server preparation or terminal input.
    public func codexStandaloneSession(sessionID:String) async throws->CodexStandaloneSession {
        guard let original=sessions[sessionID],original.agent == .codex,original.phase != .ended else {
            throw AppError.message("실행 중인 Codex 세션을 선택해주세요.")
        }
        let reader=processReader
        let records=try await Task.detached(priority:.utility){try reader()}.value
        let targets=try await codexAccountTargetReader(records)
        guard !targets.contains(where:{$0.witnesses.contains(where:{$0.pid==original.pid && $0.started==original.started})}) else {
            throw AppError.message("이 세션은 이미 연결 서버를 사용하고 있습니다. 연결 계정을 새로 확인해주세요.")
        }
        let selectedHome:String
        if let selected=try? await CodexReplyTransport.selectedQueueTarget(original) {selectedHome=selected.home}
        else {
            guard let process=records.first(where:{$0.key==original.id}),
                  let environment=ProcessEnvironment.read(process,names:["CODEX_HOME","HOME"]),
                  let home=environment["CODEX_HOME"] ?? environment["HOME"].map({$0+"/.codex"}) else {
                throw AppError.message("독립 실행의 로그인 홈을 확인하지 못했습니다.")
            }
            selectedHome=home
        }
        let home=try CodexAccountTransitionTarget.canonicalHome(selectedHome)
        try codexLoginGroupStore.validate(home:home)
        try codexIndependentLoginStore.validate(home:home)
        let executable=try await Task.detached(priority:.utility) {
            guard let process=records.first(where:{$0.key==original.id && "/dev/"+$0.tty==original.tty}),
                  let path=CodexServerLocation.executable(process),
                  CodexServerLocation.connectedHome(pid:process.pid,hints:[home]+targets.map(\.home))==nil else {
                throw AppError.message("독립 실행의 원래 프로세스·로그인 홈을 확인하지 못했습니다.")
            }
            return path
        }.value
        guard !Task.isCancelled,!remoteInputStopped,let current=sessions[sessionID],
              current.pid==original.pid,current.started==original.started,current.tty==original.tty,current.phase != .ended else {
            throw AppError.message("독립 세션을 확인하는 중 실행이 바뀌었습니다.")
        }
        return .init(session:original,home:home,executable:executable)
    }
    /// Enroll just this standalone TUI in its own home's server first. The
    /// existing migration coordinator then moves it to the selected group.
    public func prepareStandaloneCodexSessionMove(sessionID:String,destinationHome:String) async throws->CodexSessionMovePlan {
        if CodexFeatureSupport.canMoveOpenSessions {return try await prepareStandaloneCodexCohortMove(sessionID:sessionID,destinationHome:destinationHome)}
        try CodexFeatureSupport.requireSessionMove()
        let source=try await codexStandaloneSession(sessionID:sessionID)
        guard source.home != (try CodexAccountTransitionTarget.canonicalHome(destinationHome)) else {
            throw AppError.message("다른 로그인 그룹을 선택해주세요.")
        }
        _=try await codexNativeDestinationServer(home:destinationHome)
        let before=try await codexManagedServerStatus(home:source.home)
        let server=before.canPrepare ? try await prepareCodexManagedServer(home:source.home):before
        guard server.phase == .running else{throw AppError.message(server.detail)}
        let deadline=Date().addingTimeInterval(125)
        while Date()<deadline {
            try Task.checkCancellation()
            await attachStandaloneCodexSessions(home:source.home,sessionIDs:[sessionID])
            guard let state=codexSessionAttachments[sessionID] else {
                throw AppError.message(codexAttachmentWaitReasons[sessionID] ?? "작업·Goal·초안이 끝난 뒤 다시 연결해주세요.")
            }
            if state.phase == .review {throw AppError.message(state.detail)}
            if state.phase == .connected {
                let reader=processReader
                let records=try await Task.detached(priority:.utility){try reader()}.value
                let shell=state.context.shell
                let candidates=records.filter{$0.agent == .codex && $0.tty==shell.tty
                    && ProcessDiscovery.ancestors(of:$0.parent,byPID:ProcessDiscovery.index(records)).contains(where:{$0.key==shell.key})}
                guard candidates.count==1,let next=candidates.first else {
                    throw AppError.message("서버 연결 뒤 원래 터미널의 세션을 다시 확인해주세요.")
                }
                await refresh()
                // Resuming the same conversation shows a goal-resume picker.
                // Dismiss that picker without activating the preserved Goal.
                if let paused=state.pausedGoal,let thread=state.context.conversationID,
                   let current=sessions[next.key],let host=ScreenHost(kind:current.terminal),
                   let adapter=screenAdapters[host] {
                    let target=ScreenTarget(tty:current.tty,handle:current.screenHandle,jobPIDs:[next.pid],sourcePID:next.pid,sourceStarted:next.started)
                    var snapshot=try await adapter.readForValidation([target], host: host)
                    let pickerDeadline=Date().addingTimeInterval(5)
                    while Date()<pickerDeadline,!snapshot.screens.contains(where:{$0.contents.contains("Resume paused goal?")}) {
                        try await Task.sleep(for:.milliseconds(250))
                        snapshot=try await adapter.readForValidation([target], host: host)
                    }
                    if snapshot.failures.isEmpty,snapshot.screens.count==1,let raw=snapshot.screens.first?.contents,
                       raw.contains("Resume paused goal?"),raw.contains("Mark it active and continue when idle"),
                       raw.contains("Keep it paused; use /goal resume later"),raw.contains("esc back") {
                        guard try await CodexStandaloneObservation.displays(home:source.home,pid:next.pid,threadID:thread),
                              try CodexSessionAttachment.goalIfPresent(home:source.home,threadID:thread)==paused,
                              !remoteInputStopped else {throw AppError.message("원래 대화·Goal 상태가 바뀌었습니다.")}
                        let result=try await Task.detached(priority:.utility){try adapter.input(target,raw,.codex,.init(kind:.escape))}.value
                        guard result == .sent else{throw AppError.message("Goal 재개 창에서 ‘Leave paused’를 선택한 뒤 다시 연결해주세요.")}
                        let readyDeadline=Date().addingTimeInterval(5)
                        var ready=false
                        while Date()<readyDeadline {
                            try await Task.sleep(for:.milliseconds(250))
                            let screen=try await adapter.readForValidation([target], host: host)
                            if screen.failures.isEmpty,screen.screens.count==1,let contents=screen.screens.first?.contents,
                               CodexGoalScreen.ready(contents) {ready=true;break}
                        }
                        guard ready,try CodexSessionAttachment.goalIfPresent(home:source.home,threadID:thread)==paused else {
                            throw AppError.message("일시정지한 Goal과 빈 입력창을 확인한 뒤 다시 연결해주세요.")
                        }
                        await refresh()
                    }
                }
                return try await prepareCodexSessionMove(sessionID:next.key,destinationHome:destinationHome)
            }
            try await Task.sleep(for:.milliseconds(250))
        }
        throw AppError.message("독립 세션 연결 확인 시간이 지났습니다. 종료·실행 명령을 반복하지 않습니다.")
    }
    public func codexLoginGroups() async throws->[CodexLoginGroup] {
        let store=codexLoginGroupStore
        return try await Task.detached(priority:.utility){try store.list()}.value
    }
    private func sessionMigrationCoordinator()throws->CodexSessionMigrationCoordinator {
        if let existing=codexMigrationCoordinator{return existing}
        let coordinator=CodexSessionMigrationCoordinator(journal:try CodexMigrationJournal(store:store),
            services:.init(observe:{[weak self] request in
                guard let self else{throw CancellationError()}
                return try await self.codexMigrationObservation(request)
            }))
        codexMigrationCoordinator=coordinator
        return coordinator
    }
    func refreshCodexMigrationHolds() {
        do {
            let states=try sessionMigrationCoordinator().activeStates()
            codexMigrationHeldClients=Set(states.flatMap{$0.request.clients.map(\.identity)})
            codexMigrationRecoveryError=nil
        }catch {codexMigrationRecoveryError=error.localizedDescription}
    }
    private func saveCodexMigrationReconnectContext(_ context:SessionExitRecovery?,id:String)throws {
        var values=codexMigrationReconnectContexts
        values[id]=context
        try store.set("codexMigrationReconnectContexts.v1",String(decoding:JSONEncoder().encode(values),as:UTF8.self))
        codexMigrationReconnectContexts=values
    }
    func prepareCodexSessionMigration(sessionID:String,destinationHome:String) async throws->CodexSessionMigrationState {
        try CodexFeatureSupport.requireSessionMove()
        guard !remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else {
            throw AppError.message("진행 중인 로그인·계정 전환을 마친 뒤 이동해주세요.")
        }
        let epoch=codexAccountTransitionEpoch
        codexAccountTransitionBusy=true
        defer{refreshCodexMigrationHolds();if epoch==codexAccountTransitionEpoch{codexAccountTransitionBusy=false}}
        let request=try await codexMigrationRequest(sessionID:sessionID,destinationHome:destinationHome)
        let context=try await codexMigrationReconnectContext(sessionID:sessionID,request:request)
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped else{throw CancellationError()}
        try saveCodexMigrationReconnectContext(context,id:request.id)
        do {return try await sessionMigrationCoordinator().prepare(request)}
        catch {
            let original=error
            do {
                let state=try sessionMigrationCoordinator().state(id:request.id)
                if state==nil || state?.stage == .cancelled {try saveCodexMigrationReconnectContext(nil,id:request.id)}
            }catch { /* Retain the context when reservation outcome is unknown. */ }
            throw original
        }
    }
    func cancelCodexSessionMigration(id:String)throws {
        defer{refreshCodexMigrationHolds()}
        try sessionMigrationCoordinator().cancel(id:id)
        try saveCodexMigrationReconnectContext(nil,id:id)
    }
    public func prepareCodexSessionMove(sessionID:String,destinationHome:String) async throws->CodexSessionMovePlan {
        if CodexFeatureSupport.canMoveOpenSessions {
            return try await prepareCodexCohortMove(sessionID:sessionID,destinationHome:destinationHome)
        }
        return .init(try await prepareCodexSessionMigration(sessionID:sessionID,destinationHome:destinationHome))
    }
    private func cohortRestartDriver()->CodexCohortRestart {
        if let coordinator=cohortRestartCoordinator{return coordinator}
        let coordinator=CodexCohortRestart(store:store);cohortRestartCoordinator=coordinator;return coordinator
    }
    /// Observe current terminal Session IDs and the actual shared-server cohort.
    /// A private TUI connection census is not part of this preparation.
    public func prepareCodexCohortMove(sessionID:String,destinationHome:String) async throws ->CodexSessionMovePlan {
        guard !remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else {
            throw AppError.message("진행 중인 계정 변경을 먼저 마쳐주세요.")
        }
        try validateCodexLoginHome(destinationHome)
        let account=try await codexSessionAccount(sessionID:sessionID)
        let destination=try CodexAccountTransitionTarget.canonicalHome(destinationHome)
        let source=account.target.home
        let witnesses=account.target.witnesses
        let related=sessions.values.filter {session in
            session.agent == .codex && session.phase != .ended && witnesses.contains(where:{$0.pid==session.pid && $0.started==session.started && $0.tty==session.tty})
        }.sorted{$0.id<$1.id}
        guard related.count==witnesses.count,related.contains(where:{$0.id==sessionID}) else{throw AppError.message("서버의 세션 목록이 바뀌었습니다. 목록을 갱신한 뒤 다시 준비해주세요.")}
        let peer=try await Task.detached(priority:.utility) {
            _=try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home:destination))
            return try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home:source))
        }.value
        return try await captureCodexCohortMove(sessionID:sessionID,destination:destination,source:source,related:related,peer:peer,restartServer:true)
    }
    /// Enroll one independent writer after persisting its /status identity.
    /// The existing managed server and its unrelated clients remain running.
    public func prepareStandaloneCodexCohortMove(sessionID:String,destinationHome:String,automaticEnrollment:Bool=false) async throws->CodexSessionMovePlan {
        guard !remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else{throw AppError.message("진행 중인 계정 변경을 먼저 마쳐주세요.")}
        try validateCodexLoginHome(destinationHome)
        let standalone=try await codexStandaloneSession(sessionID:sessionID)
        let source=standalone.home,destination=try CodexAccountTransitionTarget.canonicalHome(destinationHome)
        let preserveStandalonePolicy=try codexIndependentLoginStore.requiresStandalone(home:source)
        let before=try await codexManagedServerStatus(home:source)
        let status:CodexManagedServerStatus
        do {status=before.canPrepare ? try await prepareCodexManagedServer(home:source):before}
        catch {
            if preserveStandalonePolicy && before.canPrepare {try await disableIndependentDaemonAutoStart(home:source,executable:standalone.executable)}
            throw error
        }
        if preserveStandalonePolicy && before.canPrepare {try await disableIndependentDaemonAutoStart(home:source,executable:standalone.executable)}
        guard status.phase == .running else{throw AppError.message("독립 실행의 원래 로그인 홈에 연결 서버를 준비하지 못했습니다. "+status.detail)}
        let peer=try await Task.detached(priority:.utility) {
            if source != destination {_=try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home:destination))}
            return try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home:source))
        }.value
        guard let original=sessions[sessionID],original.pid==standalone.pid,original.started==standalone.started,original.phase != .ended else{throw AppError.message("서버 준비 중 원래 독립 세션이 바뀌었습니다.")}
        return try await captureCodexCohortMove(sessionID:sessionID,destination:destination,source:source,related:[original],peer:peer,restartServer:false,automaticEnrollment:automaticEnrollment)
    }
    private func captureCodexCohortMove(sessionID:String,destination:String,source:String,related:[AgentSession],peer:CodexNativePeerIdentity,restartServer:Bool,automaticEnrollment:Bool=false) async throws->CodexSessionMovePlan {
        let reader=processReader
        var candidates:[TerminalProfileCandidate]=[],originals:[UUID:SessionExitRecovery]=[:]
        for session in related {
            try Task.checkCancellation()
            guard let host=ScreenHost(kind:session.terminal),screenConnections[host]?.enabled==true,screenAdapters[host]?.restart != nil else {
                throw AppError.message("관련 터미널의 화면 연결과 다시 실행 기능을 먼저 켜주세요.")
            }
            let conversation=try await statusConversationID(session)
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            guard let process=rows.first(where:{$0.key==session.id && $0.agent == .codex && "/dev/"+$0.tty==session.tty}),
                  let shell=ProcessDiscovery.ancestors(of:process.parent,byPID:ProcessDiscovery.index(rows)).first(where:{$0.tty==process.tty && SessionExitRecovery.isShell($0)}) else {
                throw AppError.message("종료 후 돌아올 원래 터미널의 셸을 확인하지 못했습니다.")
            }
            let launch=try await Task.detached(priority:.utility){try CodexSessionLaunch.capture(process)}.value
            _=try await Task.detached(priority:.utility){try launch.officialContext()}.value
            guard try CodexAccountTransitionTarget.canonicalHome(launch.providerHome)==source else{throw AppError.message("조회 중 로그인 홈이 바뀌었습니다.")}
            var recovery=SessionExitRecovery(session:session,process:process,shell:shell,conversationID:conversation)
            recovery.codexLaunch=launch
            let entry=TerminalProfileEntry(title:session.project,agent:"codex",cwd:session.cwd,conversationID:conversation,
                providerHome:source,host:session.terminal == .iterm ? .iterm:.terminal)
            candidates.append(.init(id:session.id,entry:entry,tty:session.tty));originals[entry.id]=recovery
        }
        let rows=try await Task.detached(priority:.utility){try reader()}.value
        let plan=try CodexCohortRestartPlan.capture(sourceHome:source,destinationHome:destination,candidates:candidates,records:rows,
            movingSessionIDs:[sessionID],groups:SessionGroupStore(directory:paths.directory).load())
        guard let selected=candidates.first(where:{$0.id==sessionID}),let launch=originals[selected.entry.id]?.codexLaunch else{throw AppError.message("선택한 터미널의 실행 정보를 찾지 못했습니다.")}
        let roots=candidates.map{$0.entry.conversationID},movingRoot=selected.entry.conversationID
        let captured=try await Task.detached(priority:.utility) {
            let connection=try CodexQueueConnection(home:source)
            guard try CodexOfficialExecutable.verifyServer(connection)==peer else{throw AppError.message("준비 중 원래 서버가 바뀌었습니다.")}
            // Reject an incompatible original CLI/server or database before
            // stopping any terminal. The handoff supports the pinned original
            // 0.169 schema, including absent stores initialized by that server.
            for home in Set([source,destination]) {
                _=try CodexOfficialGoalStateAccess(home:home,userHome:launch.userHome,executable:launch.executable)
                try CodexGoalTransferStore.validateHomeIfPresent(home)
                try CodexThreadHistoryTransfer.validateHomeIfPresent(home)
            }
            let scope=try CodexMigrationThread.captureScope(connection:connection,home:source,rootIDs:roots)
            let moving=try CodexMigrationThread.captureScope(connection:connection,home:source,rootIDs:[movingRoot])
            var goals:[String:CodexGoal]=[:]
            for thread in scope {
                goals[thread.id]=try CodexSessionAttachment.goalIfPresent(home:source,threadID:thread.id)
            }
            return(scope,Set(moving.map(\.id)),goals)
        }.value
        guard !remoteInputStopped else{throw CancellationError()}
        if restartServer {
            let fresh=try await codexSessionAccount(sessionID:sessionID)
            guard fresh.target.home==source,Set(fresh.target.witnesses.map{"\($0.pid):\($0.started):\($0.tty)"})==Set(plan.members.map{"\($0.pid):\($0.started):\($0.tty)"}) else{throw AppError.message("이동 준비 중 관련 서버 세션이 바뀌었습니다. 종료하지 않고 다시 확인합니다.")}
        }
        let context=CodexCohortRestartContext(planID:plan.id,selectedSessionID:sessionID,launch:launch,originalServer:peer,
            originals:originals,scope:captured.0,movingThreads:captured.1,originalGoals:captured.2,
            transfers:Dictionary(uniqueKeysWithValues:captured.1.map{($0,UUID())}),restartServer:restartServer,
            processTree:try Dictionary(uniqueKeysWithValues:plan.members.map{($0.entryID,try CodexCohortProcessFence.capture(rootID:$0.runtimeID,records:rows))}),
            automaticEnrollment:automaticEnrollment ? true:nil)
        _=try cohortRestartDriver().prepare(plan,context:context)
        return .init(cohort:plan,conversationCount:context.movingThreads.count)
    }
    public func cancelCodexSessionMove(id:String)throws {
        if let uuid=UUID(uuidString:id),try cohortRestartDriver().state(uuid) != nil {try cohortRestartDriver().cancel(uuid);return}
        try cancelCodexSessionMigration(id:id)
    }
    public func codexSessionMoveRecoveries()throws->[CodexSessionMoveRecovery] {
        let cohorts=try cohortRestartDriver().active().map {value in
            let context=try cohortContext(value.plan.id)
            return CodexSessionMoveRecovery(id:value.plan.id.uuidString.lowercased(),destinationHome:value.plan.destinationHome,
                conversationCount:context.movingThreads.count,detail:value.phase == .captured ? "이동 준비됨 · 관련 세션 종료 전":"세션 재시작·복원 진행 확인 필요 · 저장된 단계에서 계속합니다.",
                canCancel:value.phase == .captured,canReconnect:value.phase != .captured)
        }
        let coordinator=try sessionMigrationCoordinator()
        let ids=Set(try coordinator.activeStates().map{$0.request.id}).union(codexMigrationReconnectContexts.keys)
        return cohorts + (try ids.sorted().compactMap { id in
            guard let state=try coordinator.state(id:id) else {
                throw AppError.message("재연결 정보에 대응하는 이동 기록을 찾지 못했습니다: "+id)
            }
            if state.stage == .cancelled{return nil}
            let canCancel=state.execution==nil
            let canReconnect=CodexFeatureSupport.canUsePrivateSessionAttachment && state.stage == .completed && codexMigrationReconnectContexts[id] != nil
            let detail:String
            if !CodexFeatureSupport.canUsePrivateSessionAttachment {detail=canCancel
                ? "이전 방식으로 준비한 이동입니다. 취소한 뒤 현재 대화로 다시 준비해주세요."
                : "이전 방식의 실행 결과 확인이 필요합니다. 저장된 기록만으로 종료·이전 명령을 반복하지 않습니다."}
            else if canReconnect {detail="대화 이전 완료 · 원래 터미널의 목적지 연결 확인이 남아 있습니다."}
            else if canCancel {detail="이동 범위 준비됨 · 아직 대화 이전을 실행하지 않았습니다."}
            else {detail="이전 실행 결과 확인 필요 · 종료·소유권 이전 명령을 반복하지 않습니다."}
            return .init(id:id,destinationHome:state.request.destination.home,conversationCount:state.request.threads.count,
                detail:detail,canCancel:canCancel,canReconnect:canReconnect)
        })
    }
    public func codexSessionMoveProgress(id:String)throws->CodexSessionMoveProgress? {
        guard let uuid=UUID(uuidString:id),let state=try cohortRestartDriver().state(uuid) else{return nil}
        let detail:String
        switch state.phase {
        case .captured:detail="이동 범위를 저장했습니다. 아직 세션을 종료하지 않았습니다."
        case .stopping:detail="원래 터미널 \(state.plan.members.count)개의 종료를 확인하고 있습니다."
        case .restarting:detail="공식 Codex 서버와 저장된 작업 상태를 확인하고 있습니다."
        case .transferring:detail="선택한 대화와 Goal 이력을 대상 로그인 홈으로 옮기고 있습니다."
        case .restoring:detail="원래 터미널 복원 \(state.restoredTTYs.count)/\(state.plan.members.count)개 · Session ID 확인 중"
        case .groups:detail="그룹 소속·Goal·자동 승인 설정을 복원하고 있습니다."
        case .completed:detail="같은 대화의 연결과 그룹·자동 승인 설정 복원을 확인했습니다."
        case .cancelled:detail="이동 준비를 취소했습니다. 세션을 종료하지 않았습니다."
        }
        return .init(detail:detail,complete:state.phase == .completed,canCancel:state.phase == .captured)
    }
    public func performCodexSessionMove(id:String) async throws->CodexSessionAttachment {
        if let uuid=UUID(uuidString:id),try cohortRestartDriver().state(uuid) != nil {
            return try await performCodexCohortMove(uuid)
        }
        try CodexFeatureSupport.requireSessionMove()
        guard codexMigrationRunningIDs.insert(id).inserted else {
            throw AppError.message("이 이동의 실행·재연결 확인이 이미 진행 중입니다.")
        }
        defer{codexMigrationRunningIDs.remove(id)}
        guard codexMigrationReconnectContexts[id] != nil else {
            throw AppError.message("원래 터미널로 돌아올 이동 준비 정보를 확인하지 못했습니다.")
        }
        let coordinator=try sessionMigrationCoordinator()
        guard let state=try coordinator.state(id:id) else{throw AppError.message("준비한 이동을 찾지 못했습니다.")}
        if state.stage != .completed {_ = try await executeCodexSessionMigration(id:id)}
        return try await reconnectMigratedCodexSession(id:id)
    }
    private func cohortContext(_ id:UUID)throws->CodexCohortRestartContext {
        guard let text=store.value(CodexCohortRestartContext.key(id)) else{throw AppError.message("재시작 전의 터미널 복원 정보가 없습니다.")}
        let context=try JSONDecoder().decode(CodexCohortRestartContext.self,from:Data(text.utf8))
        guard context.planID==id else{throw AppError.message("세션 이동 요청의 복원 정보가 다릅니다.")}
        return context
    }
    func scheduleCohortRecovery() {
        guard !remoteInputStopped,!snapshot.paused,Date()>=nextCohortRecovery else{return}
        nextCohortRecovery=Date().addingTimeInterval(30)
        guard let active=try? cohortRestartDriver().active() else{return}
        for state in active where cohortExecutionTasks[state.plan.id]==nil && !cohortRecoveryScheduled.contains(state.plan.id) {
            let id=state.plan.id
            Task { [weak self] in
                await self?.recoverCodexCohortMove(id)
            }
        }
    }
    public func recoverCodexCohortMoves() async {
        guard !remoteInputStopped,!snapshot.paused,let pending=try? cohortRestartDriver().active() else{return}
        for state in pending {await recoverCodexCohortMove(state.plan.id)}
    }
    private func recoverCodexCohortMove(_ id:UUID) async {
        guard !Task.isCancelled,!remoteInputStopped,!snapshot.paused,cohortExecutionTasks[id]==nil,
              !cohortRecoveryScheduled.contains(id),let state=try? cohortRestartDriver().state(id),
              state.phase != .cancelled,state.phase != .completed else{return}
        cohortRecoveryScheduled.insert(id);defer{cohortRecoveryScheduled.remove(id)}
        if state.phase == .captured {
            guard (try? cohortContext(id).automaticEnrollment)==true,
                  !officialAttachmentHomes.contains(state.plan.sourceHome) else{return}
            // No stop/launch can precede the durable .stopping transition.
            // Re-evaluate idle state, drafts, Goal and Session ID through a new
            // automatic proposal instead of replaying stale preparation.
            do {
                try cohortRestartDriver().cancel(id)
                cohortHeldSessionIDs.subtract(state.plan.members.map(\.runtimeID))
            }catch{}
            return
        }
        cohortHeldSessionIDs.formUnion(state.plan.members.map(\.runtimeID))
        _=try? await performCodexCohortMove(id)
    }
    private func saveCohortContext(_ context:CodexCohortRestartContext)throws {
        try store.set(CodexCohortRestartContext.key(context.planID),String(decoding:JSONEncoder().encode(context),as:UTF8.self))
    }
    private func performCodexCohortMove(_ id:UUID) async throws->CodexSessionAttachment {
        guard let initial=try cohortRestartDriver().state(id),initial.phase != .cancelled else{throw AppError.message("유효한 세션 이동 준비가 없습니다.")}
        let context=try cohortContext(id),plan=initial.plan
        if initial.phase == .captured {
            let originalPeer=try await Task.detached(priority:.utility){try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home:plan.sourceHome))}.value
            guard originalPeer==context.originalServer else{throw AppError.message("준비한 뒤 서버가 바뀌었습니다. 세션을 종료하지 않고 준비를 다시 확인합니다.")}
            for member in plan.members {
                guard let session=sessions[member.runtimeID],session.phase != .ended,
                      let entry=plan.original.entries.first(where:{$0.id==member.entryID}),
                      try await statusConversationID(session)==entry.conversationID else {
                    throw AppError.message("준비한 뒤 현재 대화가 바뀌었습니다. 준비를 취소하고 다시 확인해주세요.")
                }
            }
        }
        let execution:Task<CodexCohortRestartState,Error>
        if let current=cohortExecutionTasks[id] {execution=current}
        else {
            cohortHeldSessionIDs.formUnion(plan.members.map(\.runtimeID))
            execution=Task { [self] in
                let deadline=Date().addingTimeInterval(180)
                var state=initial
                repeat {
                    try Task.checkCancellation()
                    state=try await cohortRestartDriver().advance(id,services:cohortRuntimeServices(id,plan:plan))
                    if state.phase == .completed {cohortHeldSessionIDs.subtract(plan.members.map(\.runtimeID));return state}
                    try await Task.sleep(for:.seconds(1))
                }while Date()<deadline
                return state
            }
            cohortExecutionTasks[id]=execution
        }
        defer{cohortExecutionTasks.removeValue(forKey:id)}
        let state=try await withTaskCancellationHandler(operation:{try await execution.value},onCancel:{execution.cancel()})
        guard let selected=plan.members.first(where:{$0.runtimeID==context.selectedSessionID}),let original=context.originals[selected.entryID] else{throw AppError.message("선택한 원래 터미널의 복원 정보를 찾지 못했습니다.")}
        var result=CodexSessionAttachment(context:original,home:plan.destinationHome)
        result.executionMode = .server
        result.phase=state.phase == .completed ? .connected:.verifying
        result.detail=state.phase == .completed ? "선택한 터미널의 이동과 관련 터미널·그룹 재연결을 확인했습니다.":"원래 터미널에서 같은 대화가 연결되는지 확인 중입니다. 저장된 요청으로 복원을 계속할 수 있습니다."
        if state.phase == .completed {try saveCodexSessionAttachment(result)}
        return result
    }
    private func cohortRuntimeServices(_ id:UUID,plan:CodexCohortRestartPlan)throws->CodexCohortRestartServices {
        let reader=processReader,database=paths.database
        return .init(validate:{[self] in
            try Task.checkCancellation()
            guard !remoteInputStopped,!snapshot.paused else{throw CancellationError()}
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            guard let state=try cohortRestartDriver().state(id) else{throw AppError.message("재시작 진행 기록이 없습니다.")}
            for member in plan.members {
                if let live=rows.first(where:{$0.pid==member.pid && $0.started==member.started}) {
                    guard live.agent == .codex,"/dev/"+live.tty==member.tty else{throw AppError.message("원래 프로세스의 프로그램이나 터미널이 바뀌었습니다. 다른 프로그램은 종료하지 않았습니다.")}
                }
                let cli=rows.filter{$0.agent == .codex && "/dev/"+$0.tty==member.tty && $0.isForeground}
                if state.phase == .captured || state.phase == .stopping {
                    guard cli.allSatisfy({$0.key==member.runtimeID}) else{throw AppError.message("원래 터미널에 다른 Codex가 실행되어 중단하지 않았습니다.")}
                } else if state.phase == .restarting || state.phase == .transferring {
                    guard cli.isEmpty else{throw AppError.message("복원 전에 원래 터미널에서 새 Codex가 시작됐습니다. 새 작업은 중단하지 않았습니다.")}
                }
            }
        },originalAlive:{[self] member in
            let context=try cohortContext(id)
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            return rows.contains(where:{$0.key==member.runtimeID}) || !CodexCohortProcessFence.live(context.processTree?[member.entryID] ?? [],records:rows).isEmpty
        },stop:{[self] member in
            let terminate=processTerminator
            var context=try cohortContext(id)
            let expected=context.originals[member.entryID]?.codexLaunch?.executable
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            let owned=try CodexCohortProcessFence.capture(rootID:member.runtimeID,records:rows,previous:context.processTree?[member.entryID] ?? [])
            if context.processTree?[member.entryID] != owned {
                if context.processTree==nil {context.processTree=[:]}
                context.processTree?[member.entryID]=owned
                try saveCohortContext(context)
            }
            try await Task.detached(priority:.utility) {
                if let original=try reader().first(where:{$0.key==member.runtimeID && "/dev/"+$0.tty==member.tty}) {
                    guard original.agent == .codex,let expected,ProcessEnvironment.executablePath(original)==expected else{throw AppError.message("원래 Codex 실행 파일이 바뀌어 종료 요청을 보내지 않았습니다.")}
                    if !terminate(original),try reader().contains(where:{$0.key==original.key}) {throw AppError.message("원래 Codex의 종료 요청을 전달하지 못했습니다.")}
                }
                for witness in owned where witness.key != member.runtimeID {
                    guard let current=try reader().first(where:{$0.key==witness.key}) else{continue}
                    if !terminate(current),try reader().contains(where:{$0.key==current.key}) {throw AppError.message("원래 Codex의 하위 작업 종료를 기다리고 있습니다.")}
                }
            }.value
        },serverRestarted:{[self] in
            let context=try cohortContext(id)
            return try await Task.detached(priority:.utility){try CodexCohortRuntime.restarted(context,plan:plan)}.value
        },restartServer:{[self] in
            let context=try cohortContext(id)
            let updated=try await CodexCohortRuntime.restart(context,plan:plan,save:{[self] value in
                try await MainActor.run {guard !self.remoteInputStopped else{throw CancellationError()};try self.saveCohortContext(value)}
            })
            try saveCohortContext(updated)
        },transferComplete:{[self] in
            try await CodexCohortRuntime.transferred(cohortContext(id),plan:plan,database:database)
        },advanceTransfer:{[self] in
            try await CodexCohortRuntime.transfer(cohortContext(id),plan:plan,database:database)
        },observeRestored:{[self] entry,member in
            await refreshDiscovery()
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            let matches=rows.filter{$0.agent == .codex && $0.isForeground && "/dev/"+$0.tty==member.tty && $0.key != member.runtimeID}
            guard matches.count==1,let record=matches.first,let current=sessions[record.key],let home=entry.providerHome else{return nil}
            let correct=try await Task.detached(priority:.utility) {
                let peer=try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home:home))
                return CodexServerLocation.connectedHome(pid:record.pid,hints:[home],peerPID:Int32(peer.pid))==(try CodexAccountTransitionTarget.canonicalHome(home))
            }.value
            guard correct else{return nil}
            if try await leaveCohortGoalPaused(current,entry:entry,context:cohortContext(id)){return nil}
            guard let observed=try? await statusConversationID(current) else{return nil}
            guard observed==entry.conversationID else{throw AppError.message("복원된 터미널의 현재 대화가 저장한 대화와 다릅니다. 실행을 반복하지 않았습니다.")}
            groupStatusIdentities[current.id] = GroupStatusIdentity(session: current, conversationID: observed, home: home)
            return member.tty
        },restore:{[self] entry,member in
            let context=try cohortContext(id)
            guard let original=context.originals[member.entryID],let host=ScreenHost(kind:original.session.terminal),let adapter=screenAdapters[host],let restart=adapter.restart else{throw AppError.message("원래 터미널의 실행 경로를 확인하지 못했습니다.")}
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            guard let shell=original.verifiedShell(in:rows) else{throw RemoteHTTPError(409,"원래 터미널의 빈 셸을 기다리고 있습니다.",diagnostics:["delivery":"not_started"])}
            let target=ScreenTarget(tty:member.tty,handle:original.session.screenHandle,jobPIDs:[shell.pid],sourcePID:shell.pid,sourceStarted:shell.started)
            let frame=try await adapter.readForValidation([target], host: host).screens.first(where:{$0.tty==member.tty})?.contents
            guard let frame,SessionExitRecovery.emptyShellPrompt(frame),let home=entry.providerHome else{throw RemoteHTTPError(409,"원래 셸의 빈 입력창을 기다리고 있습니다.",diagnostics:["delivery":"not_started"])}
            let command=try await Task.detached(priority:.utility) {
                var environment=ProcessInfo.processInfo.environment
                if let path=context.launch.path {environment["PATH"]=path}
                guard let cli=try CodexOfficialExecutable.resolve(home:home,userHome:context.launch.userHome,executable:context.launch.executable,environment:environment) else{throw AppError.message("공식 Codex CLI를 찾지 못했습니다.")}
                let args=try cli.terminalInvocation(["--remote","unix://","resume",entry.conversationID])
                return SessionExitRecovery.commandLine("cd -- "+HookInstaller.quote(entry.cwd)+" && "+args.map(HookInstaller.quote).joined(separator:" "), for: shell)
            }.value
            let delivery=try await Task.detached(priority:.utility){try restart(target,frame,command)}.value
            guard delivery == .sent else{throw RemoteHTTPError(409,"화면이 바뀌어 복원 명령을 전달하지 않았습니다.",diagnostics:["delivery":"not_started"])}
        },restoreGroups:{[self] profile,ttys in
            let context=try cohortContext(id)
            let results=profile.entries.compactMap{entry in ttys[entry.id].map{TerminalProfileRestoreResult(id:entry.id,phase:.opened,detail:"같은 대화 연결 확인",tty:$0)}}
            let previous=plan.members.compactMap{member in plan.original.entries.first(where:{$0.id==member.entryID}).map{TerminalProfileCandidate(id:member.runtimeID,entry:$0,tty:member.tty)}}
            try await restoreTerminalProfileGroups(profile,results:results,previous:previous)
            try await CodexCohortRuntime.resumeGoals(context,plan:plan)
            for member in plan.members {
                guard let original=context.originals[member.entryID],let tty=ttys[member.entryID],
                      let current=sessions.values.first(where:{$0.tty==tty && $0.agent == .codex && $0.phase != .ended && $0.id != member.runtimeID}),
                      let entry=profile.entries.first(where:{$0.id==member.entryID}) else{throw AppError.message("그룹 복원 뒤 현재 터미널 연결을 확인하지 못했습니다.")}
                try await connectCodexApprovals(sessionID:current.id,threadID:entry.conversationID)
                guard let host=ScreenHost(kind:current.terminal),screenConnections[host]?.enabled==true else{throw AppError.message("복원한 원래 터미널의 화면 연결이 끊겼습니다.")}
                let frame=try await remoteTerminal(sessionID:current.id,realtime:true,textOnly:true, requireFresh: true)
                // Discovery creates a new runtime with no monitor channel. Do
                // not race the next background poll when restoring its opt-in.
                try Task.checkCancellation()
                guard !remoteInputStopped,!snapshot.paused,screenConnections[host]?.enabled==true,
                      let live=sessions[current.id],live.pid==current.pid,live.started==current.started,
                      live.tty==current.tty,live.phase != .ended else{throw AppError.message("자동 승인 설정을 복원하기 전에 원래 터미널 연결이 바뀌었습니다.")}
                sessions[current.id]?.channel=host.channel
                receiveHostScreen(sessionID:current.id,raw:frame.screen,host:host,at:frame.observedAt)
                try setAutomatic(current.id,enabled:original.session.automatic)
            }
        })
    }
    /// The official TUI can ask to resume a paused Goal on cold selection.
    /// Dismiss only this exact chooser, retaining the verified Goal instance;
    /// original active Goals resume later through the lifecycle coordinator.
    private func leaveCohortGoalPaused(_ original:AgentSession,entry:TerminalProfileEntry,context:CodexCohortRestartContext) async throws->Bool {
        guard let expected=context.originalGoals[entry.conversationID],let home=entry.providerHome,
              let host=ScreenHost(kind:original.terminal),screenConnections[host]?.enabled==true,
              let adapter=screenAdapters[host] else{return false}
        let frame=try await remoteTerminal(sessionID:original.id,realtime:true,textOnly:true, requireFresh: true)
        let raw=frame.screen
        guard raw.contains("Resume paused goal?"),raw.contains("Mark it active and continue when idle"),
              raw.contains("Keep it paused; use /goal resume later"),raw.contains("esc back") else{return false}
        guard !nativeUserInputHasPriority(original.id),!remoteUserInputHasPriority(original.id),!automaticInputBusy(original.id),
              !remoteInputStopped,!snapshot.paused else{return true}
        let goal=try await Task.detached(priority:.utility) {
            let connection=try CodexQueueConnection(home:home)
            _=try CodexOfficialExecutable.verifyServer(connection)
            return try CodexGoalTransport.readWithIdentity(connection,home:home,threadID:entry.conversationID)
        }.value
        guard let goal,let instance=expected.instanceID,goal.instanceID==instance,goal.status == .paused,
              goal.objective==expected.objective,goal.createdAt==expected.createdAt,goal.tokenBudget==expected.tokenBudget,
              goal.tokensUsed>=expected.tokensUsed,goal.timeUsedSeconds>=expected.timeUsedSeconds else {
            throw AppError.message("복원한 Goal의 신원·일시정지 상태가 바뀌어 재개 선택창에 입력하지 않았습니다.")
        }
        try Task.checkCancellation()
        guard let current=sessions[original.id],current.pid==original.pid,current.started==original.started,
              current.tty==original.tty,current.phase != .ended,!remoteInputStopped,!snapshot.paused,
              !nativeUserInputHasPriority(original.id),!remoteUserInputHasPriority(original.id) else{return true}
        let verify=remoteProcessVerifier
        let target=ScreenTarget(tty:current.tty,handle:current.screenHandle,jobPIDs:[current.pid],sourcePID:current.pid,sourceStarted:current.started)
        let result=try await Task.detached(priority:.utility) {
            guard try verify(current) else{throw AppError.message("복원한 Codex 프로세스가 바뀌었습니다.")}
            return try adapter.input(target,raw,.codex,.init(kind:.escape))
        }.value
        guard result == .sent else{throw RemoteHTTPError(409,"Goal 재개 선택창이 바뀌어 입력하지 않았습니다.",diagnostics:["delivery":"not_started"])}
        return true
    }
    func codexMigrationReconnectContext(sessionID:String,request:CodexSessionMigrationRequest) async throws->SessionExitRecovery {
        guard let session=sessions[sessionID],session.phase != .ended,session.agent == .codex,
              let host=ScreenHost(kind:session.terminal),screenConnections[host]?.enabled==true,
              screenAdapters[host]?.restart != nil,
              request.clients.contains(where:{$0.identity.pid==session.pid && $0.identity.started==session.started
                  && $0.identity.tty==session.tty}) else {
            throw AppError.message("이동 후 돌아올 원래 세션과 터미널 연결을 확인해주세요.")
        }
        let runtime=try await codexNativeRuntime(sessionID:sessionID)
        let active=runtime.connection.tuiActiveThreadIDs
        guard active.count==1,let thread=active.first,request.threads.contains(where:{$0.id==thread && $0.parentID==nil}) else {
            throw AppError.message("이동 후 재개할 현재 부모 대화를 확인하지 못했습니다.")
        }
        let reader=processReader
        let records=try await Task.detached(priority:.utility){try reader()}.value
        guard let process=records.first(where:{$0.pid==session.pid && $0.started==session.started}),process.isForeground,
              let shell=ProcessDiscovery.ancestors(of:process.parent,byPID:ProcessDiscovery.index(records))
                .first(where:{$0.tty==process.tty && SessionExitRecovery.isShell($0)}),
              !CodexSessionAttachment.hasIndependentChildWork(process:process,records:records),
              let current=sessions[sessionID],current.pid==session.pid,current.started==session.started,current.phase != .ended else {
            throw AppError.message("원래 Codex의 셸이나 실행 중인 하위 작업을 확인해주세요.")
        }
        var context=SessionExitRecovery(session:session,process:process,shell:shell,conversationID:thread)
        context.executable=request.source.cliIdentity
        context.codexLaunch=try await Task.detached(priority:.utility){try CodexSessionLaunch.capture(process)}.value
        return context
    }
    /// Internal until the caller also owns the terminal reconnection lifecycle.
    func reconnectMigratedCodexSession(id:String) async throws->CodexSessionAttachment {
        guard let context=codexMigrationReconnectContexts[id],let moved=try sessionMigrationCoordinator().state(id:id),
              moved.stage == .completed,let host=ScreenHost(kind:context.session.terminal),
              screenConnections[host]?.enabled==true,let adapter=screenAdapters[host],let restart=adapter.restart else {
            throw AppError.message("완료된 이동과 원래 터미널의 재연결 정보를 확인해주세요.")
        }
        let key="codexMigrationReconnectPlan:"+id
        let destinationHome=moved.request.destination.home,threadIDs=moved.request.threads.map(\.id)
        let executionMode:CodexSessionAttachment.ExecutionMode = try codexIndependentLoginStore.requiresStandalone(home:destinationHome) ? .standalone:.server
        let sourceConnectionHome=try CodexAccountTransitionTarget.canonicalHome(moved.request.source.home)
        let destinationConnectionHome=try CodexAccountTransitionTarget.canonicalHome(destinationHome)
        try await Task.detached(priority:.utility) {
            let connection=try CodexQueueConnection(home:destinationHome)
            _ = try CodexOfficialExecutable.verifyServer(connection)
            for thread in threadIDs {
                try Task.checkCancellation()
                let response=try connection.request("thread/read",["threadId":thread,"includeTurns":false])
                guard let row=response["thread"] as? JSONObject,row["id"] as? String==thread,let path=row["path"] as? String else {
                    throw AppError.message("목적지 대화의 보관 상태를 확인하지 못했습니다.")
                }
                if path.contains("/archived_sessions/") {
                    _=try connection.request("thread/unarchive",["threadId":thread],classifyError:true)
                }
            }
        }.value
        var plan:CodexSessionAttachment
        if let saved=store.value(key),!saved.isEmpty {plan=try JSONDecoder().decode(CodexSessionAttachment.self,from:Data(saved.utf8))}
        else {plan=try CodexSessionAttachment.migrated(context:context,state:moved,executionMode:executionMode)}
        guard (plan.executionMode ?? .server)==executionMode else {
            throw AppError.message("저장한 재연결 방식과 목적지 홈이 다릅니다. 실행 명령을 반복하지 않았습니다.")
        }
        let original=context.session,reader=processReader,epoch=codexAccountTransitionEpoch
        if plan.context.codexLaunch==nil,![.launchReserved,.verifying,.connected,.review].contains(plan.phase) {
            let savedContext=context
            plan.context.codexLaunch=try await Task.detached(priority:.utility) {
                try CodexSessionLaunch.forAttachment(savedContext,home:destinationHome,records:reader())
            }.value
            try store.set(key,String(decoding:JSONEncoder().encode(plan),as:UTF8.self))
        }
        let launchAttachment=plan
        let resolveRuntime=codexAttachmentRuntime
        // Attest before sending /exit. A failed replacement leaves the original
        // session open and the durable delivery receipt unchanged.
        let preflight:CodexCLIContext?
        if [.ready,.needsTab,.needsPause].contains(plan.phase) {
            guard let launchIdentity=launchAttachment.context.codexLaunch else{throw AppError.message("원래 Codex 실행 환경을 확인하지 못했습니다.")}
            preflight=try await resolveRuntime(launchIdentity,destinationHome,executionMode)
        }else{preflight=nil}
        func authorized()throws {
            try Task.checkCancellation()
            guard !remoteInputStopped,!snapshot.paused,epoch==codexAccountTransitionEpoch else{throw CancellationError()}
        }
        func screen(_ target:ScreenTarget) async throws->String {
            try authorized()
            let result=try await adapter.readForValidation([target], host: host)
            guard result.failures.isEmpty,result.screens.count==1,let raw=result.screens.first?.contents else {
                throw AppError.message("재연결할 터미널 화면을 확인하지 못했습니다.")
            }
            try authorized();return raw
        }
        let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,jobPIDs:[original.pid],sourcePID:original.pid,sourceStarted:original.started)
        let services=CodexSessionAttachmentServices(exit:{
            try authorized()
            try preflight?.verifyUnchanged()
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            guard let process=rows.first(where:{$0.pid==original.pid && $0.started==original.started}),process.isForeground,
                  !CodexSessionAttachment.hasIndependentChildWork(process:process,records:rows),
                  CodexServerLocation.connectedHome(pid:process.pid,hints:[sourceConnectionHome])==sourceConnectionHome else {
                throw AppError.message("이동한 원본 Codex의 실행·서버 연결이 바뀌었습니다.")
            }
            let before=try await screen(target)
            guard CodexGoalScreen.ready(before) else{throw AppError.message("원본 Codex의 작업·질문·작성 중 입력을 확인해주세요.")}
            // Explicit paste avoids Codex treating a fast text+Enter burst as
            // multiline draft input and leaving /exit unsubmitted.
            return try await Task.detached(priority:.utility){try adapter.input(target,before,.codex,.init(kind:.message,text:"/exit")) == .sent}.value
        },shellReady:{
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            guard let shell=context.verifiedShell(in:rows) else{return false}
            let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,jobPIDs:[shell.pid],sourcePID:shell.pid,sourceStarted:shell.started)
            return SessionExitRecovery.emptyShellPrompt(try await screen(target))
        },launch:{
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            guard let shell=context.verifiedShell(in:rows) else{throw AppError.message("원래 빈 셸을 확인하지 못했습니다.")}
            guard let launchIdentity=launchAttachment.context.codexLaunch else{throw AppError.message("원래 Codex 실행 환경을 확인하지 못했습니다.")}
            let cli=try await resolveRuntime(launchIdentity,destinationHome,executionMode)
            if executionMode == .standalone {
                try await self.disableIndependentDaemonAutoStart(home:destinationHome,executable:cli.executable)
            }
            let command=try launchAttachment.command(using:cli)
            let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,jobPIDs:[shell.pid],sourcePID:shell.pid,sourceStarted:shell.started)
            let before=try await screen(target)
            guard SessionExitRecovery.emptyShellPrompt(before) else{throw AppError.message("셸 입력창이 비어 있지 않습니다.")}
            try cli.verifyUnchanged()
            return try await Task.detached(priority:.utility){try restart(target,before,command) == .sent}.value
        },verify:{
            try authorized()
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            let candidates=rows.filter{$0.agent == .codex && $0.tty==context.shell.tty && $0.key != original.id
                && ProcessDiscovery.ancestors(of:$0.parent,byPID:ProcessDiscovery.index(rows)).contains(where:{$0.key==context.shell.key})}
            guard candidates.count==1,let next=candidates.first,let thread=context.conversationID else{return false}
            let connected=CodexServerLocation.connectedHome(pid:next.pid,hints:[destinationConnectionHome])
            let loaded:Bool
            if executionMode == .standalone {
                guard connected==nil else{return false}
                loaded=await Task.detached(priority:.utility){
                    guard let location=try? CodexThreadLocation.locate(paths:ProcessOpenFiles.codexRolloutPaths(pid:next.pid,expectedStart:next.started)) else{return false}
                    return location.threadID==thread && (try? CodexAccountTransitionTarget.canonicalHome(URL(fileURLWithPath:location.database).deletingLastPathComponent().path))==destinationConnectionHome
                }.value
            }else {
                guard connected==destinationConnectionHome else{return false}
                loaded=try await Task.detached(priority:.utility){
                let response=try CodexQueueConnection(home:moved.request.destination.home).request("thread/read",["threadId":thread,"includeTurns":false])
                guard let row=response["thread"] as? JSONObject else{return false}
                return row["id"] as? String==thread && CodexQueueTransport.isLoadedRoot(row,cwd:original.cwd)
                }.value
            }
            guard loaded else{return false}
            try self.store.set("automatic:"+next.key,original.automatic ? "true":"false")
            self.sessions[next.key]?.automatic=original.automatic
            return true
        })
        if [.review,.launchReserved,.verifying,.connected].contains(plan.phase),try await services.verify() {
            plan.phase = .connected
            plan.detail="실행 명령을 반복하지 않고 목적지의 같은 대화 연결을 확인했습니다."
            try store.set(key,String(decoding:JSONEncoder().encode(plan),as:UTF8.self))
            try saveCodexMigrationReconnectContext(nil,id:id)
            return plan
        }
        repeat {
            plan=try await services.advance(plan,save:{value in
                try self.store.set(key,String(decoding:JSONEncoder().encode(value),as:UTF8.self))
            })
            if plan.phase == .connected {try saveCodexMigrationReconnectContext(nil,id:id);return plan}
            if plan.phase == .review {return plan}
            try await Task.sleep(for:.seconds(1))
        }while true
    }
    func executeCodexSessionMigration(id:String) async throws->CodexSessionMigrationState {
        try CodexFeatureSupport.requireSessionMove()
        guard !remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else {
            throw AppError.message("진행 중인 로그인·계정 전환을 마친 뒤 이동해주세요.")
        }
        let coordinator=try sessionMigrationCoordinator()
        guard let state=try coordinator.state(id:id),state.stage == .prepared,state.execution==nil else {
            throw AppError.message("준비된 이동을 확인하지 못했습니다. 이전 실행을 반복하지 않습니다.")
        }
        let epoch=codexAccountTransitionEpoch
        codexAccountTransitionBusy=true
        defer{refreshCodexMigrationHolds();if epoch==codexAccountTransitionEpoch{codexAccountTransitionBusy=false}}
        @Sendable func runtime(_ endpoint:CodexMigrationEndpoint) async throws->CodexNativeServerRuntime {
            guard let component=endpoint.serverID.split(separator:":").first,let pid=Int32(component),pid>0 else {
                throw AppError.message("이동 서버의 프로세스를 확인하지 못했습니다.")
            }
            return try await CodexNativeServerRuntime.resolve(home:endpoint.home,serverPID:pid)
        }
        async let sourceRuntime=runtime(state.request.source)
        async let destinationRuntime=runtime(state.request.destination)
        let (source,destination)=try await (sourceRuntime,destinationRuntime)
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped else{throw CancellationError()}
        var clientHolds:[CodexNativeTerminalInputHold]=[]
        defer{for hold in clientHolds{try? hold.release();hold.close()}}
        for client in state.request.clients {
            let pair=try await CodexNativeRuntimePair.resolve(home:client.home,tuiPID:client.identity.pid,serverPID:Int32(source.peer.pid))
            let hold=try CodexNativeTerminalInputHold(path:pair.tuiControlSocket,expected:pair.connection)
            try hold.pause()
            clientHolds.append(hold)
        }
        let ids=state.request.threads.map(\.id)
        let sourceLease=try CodexNativeSelectedInputLease(path:source.controlSocket,expectedServerPeer:source.peer,threadIDs:ids)
        defer{sourceLease.close()}
        let destinationLease=try CodexNativeSelectedInputLease(path:destination.controlSocket,expectedServerPeer:destination.peer,threadIDs:ids)
        defer{destinationLease.close()}
        return try await coordinator.executePrepared(id:id,source:source,destination:destination,
            sourceLease:sourceLease,destinationLease:destinationLease,clientHolds:clientHolds)
    }
    func codexNativeDestinationServer(home:String) async throws->CodexNativeServerRuntime {
        let canonical=try CodexAccountTransitionTarget.canonicalHome(home)
        let standard=try CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory()+"/.codex")
        let groups=try await codexLoginGroups()
        let independent=try await codexIndependentLogins()
        guard canonical==standard || groups.contains(where:{(try? CodexAccountTransitionTarget.canonicalHome($0.home))==canonical})
                || independent.contains(where:{(try? CodexAccountTransitionTarget.canonicalHome($0.home))==canonical}) else {
            throw AppError.message("대상 로그인 그룹을 다시 선택해주세요.")
        }
        let (identity,server)=try await CodexServerAccountIdentity.read(home:canonical)
        guard identity.authenticated,server>0,!remoteInputStopped else {
            throw AppError.message("대상 로그인 그룹의 실행 서버와 계정을 확인해주세요.")
        }
        _ = try await Task.detached(priority:.utility){try CodexNativeRuntimeRoot.prepare()}.value
        let runtime=try await CodexNativeServerRuntime.resolve(home:canonical,serverPID:server)
        guard runtime.peer.pid==UInt32(server),runtime.peer.effectiveUid==getuid(),runtime.peer.auditPidVersion>0 else {
            throw AppError.message("대상 그룹의 네이티브 서버 연결을 확인하지 못했습니다.")
        }
        return runtime
    }
    func codexMigrationRequest(sessionID:String,destinationHome:String) async throws->CodexSessionMigrationRequest {
        guard let session=sessions[sessionID],session.agent == .codex,session.phase != .ended else {
            throw AppError.message("이동할 Codex 세션을 선택해주세요.")
        }
        let account=try await codexSessionAccount(sessionID:sessionID)
        let pair=try await codexNativeRuntime(sessionID:sessionID)
        let source=try await CodexNativeServerRuntime.resolve(home:account.target.home,serverPID:Int32(pair.connection.serverPeer.pid))
        let destination=try await codexNativeDestinationServer(home:destinationHome)
        let (destinationAccount,_)=try await CodexServerAccountIdentity.read(home:destinationHome)
        let reader=processReader
        let records=try await Task.detached(priority:.utility){try reader()}.value
        guard let process=records.first(where:{$0.pid==session.pid && $0.started==session.started}) else {
            throw AppError.message("이동할 세션의 프로세스가 바뀌었습니다.")
        }
        let sourceEndpoint=try CodexMigrationEndpoint.capture(home:account.target.home,runtime:source,account:account.identity)
        let home=sourceEndpoint.home
        let client=try pair.connection.migrationClient(process:process,home:home)
        let roots=client.threadIDs
        let threads=try await Task.detached(priority:.utility) {
            try CodexMigrationThread.captureScope(connection:CodexQueueConnection(home:home),home:home,rootIDs:roots)
        }.value
        guard !remoteInputStopped,let current=sessions[sessionID],current.pid==session.pid,
              current.started==session.started,current.phase != .ended else{throw CancellationError()}
        return .init(id:UUID().uuidString.lowercased(),
            source:sourceEndpoint,
            destination:try CodexMigrationEndpoint.capture(home:destinationHome,runtime:destination,account:destinationAccount),
            clients:[client],threads:threads)
    }
    func codexMigrationObservation(_ request:CodexSessionMigrationRequest) async throws->CodexSessionMigrationObservation {
        let reader=processReader
        let records=try await Task.detached(priority:.utility){try reader()}.value
        let targets=try await codexAccountTargetReader(records)
        var endpoints:[CodexMigrationEndpoint]=[],clients:[CodexMigrationClient]=[]
        for home in [request.source.home,request.destination.home] {
            try validateCodexLoginHome(home)
            let (account,pid)=try await CodexServerAccountIdentity.read(home:home)
            let runtime=try await CodexNativeServerRuntime.resolve(home:home,serverPID:pid)
            endpoints.append(try CodexMigrationEndpoint.capture(home:home,runtime:runtime,account:account))
            let canonical=try CodexAccountTransitionTarget.canonicalHome(home)
            let witnesses=targets.first(where:{$0.home==canonical})?.witnesses ?? []
            if !witnesses.isEmpty {
                let census=try await CodexNativeRuntimePair.resolveCensus(home:home,serverPID:pid,clientPIDs:witnesses.map(\.pid))
                for pair in census {
                    guard let process=records.first(where:{UInt32($0.pid)==pair.connection.tuiPeer.pid}),
                          witnesses.contains(where:{$0.pid==process.pid && $0.started==process.started}) else {
                        throw AppError.message("이동 준비 중 Codex 세션 연결이 바뀌었습니다.")
                    }
                    clients.append(try pair.connection.migrationClient(process:process,home:home))
                }
            }else {
                let inventory=try await CodexNativeObservation.query(path:runtime.inventorySocket)
                let body=try JSONSerialization.jsonObject(with:inventory.data) as? JSONObject
                guard inventory.peer.identity==runtime.peer,let connections=body?["connections"] as? [JSONObject],connections.isEmpty else {
                    throw AppError.message("로그인 그룹 서버에 식별되지 않은 세션 연결이 있습니다.")
                }
            }
        }
        let home=request.source.home,roots=request.clients.flatMap(\.threadIDs)
        let threads=try await Task.detached(priority:.utility) {
            let connection=try CodexQueueConnection(home:home)
            return try CodexMigrationThread.captureScope(connection:connection,home:home,rootIDs:Array(Set(roots)))
        }.value
        try Task.checkCancellation()
        guard !remoteInputStopped else{throw CancellationError()}
        return .init(source:endpoints[0],destination:endpoints[1],clients:clients,threads:threads,
            completeClients:true,completeThreads:true)
    }
    public func createCodexLoginGroup(name:String) async throws->CodexLoginGroup {
        guard !remoteInputStopped else{throw CancellationError()}
        let store=codexLoginGroupStore
        let group=try await Task.detached(priority:.utility){try store.create(name:name)}.value
        objectWillChange.send()
        return group
    }
    public func renameCodexLoginGroup(id:UUID,name:String) async throws->CodexLoginGroup {
        try Task.checkCancellation()
        guard !remoteInputStopped else{throw CancellationError()}
        let store=codexLoginGroupStore
        let group=try await Task.detached(priority:.utility){try store.rename(id:id,name:name)}.value
        objectWillChange.send()
        return group
    }
    public func codexServerSetupHomes(includeStoredGroups:Bool=true) async throws -> [String] {
        let reader=codexAccountProcessReader
        var homes=try await Task.detached(priority:.utility){
            Set(try reader().filter{$0.agent == .codex}.compactMap {record in
                ProcessEnvironment.read(record,names:["CODEX_HOME"])?["CODEX_HOME"].flatMap{try? CodexAccountTransitionTarget.canonicalHome($0)}
            })
        }.value
        try Task.checkCancellation()
        if includeStoredGroups {for group in try await codexLoginGroups(){homes.insert(try CodexAccountTransitionTarget.canonicalHome(group.home))}}
        // A detached session must not be silently enrolled again by discovery.
        for independent in try await codexIndependentLogins() {
            if !independent.usesDedicatedServer {homes.remove(try CodexAccountTransitionTarget.canonicalHome(independent.home))}
        }
        return homes.sorted()
    }
    /// One automatic attempt per home and manager lifetime, including failures.
    public func ensureCodexManagedServers() async {
        guard !Task.isCancelled,!remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else{return}
        let epoch=codexAccountTransitionEpoch
        do {
            let homes=try await codexServerSetupHomes(includeStoredGroups:false)
            for home in Set(homes+[try CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory()+"/.codex")]).sorted() {
                guard !Task.isCancelled,epoch==codexAccountTransitionEpoch,!remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else{return}
                guard codexManagedServerAutomaticHomes.insert(home).inserted else{continue}
                do {
                    let status=try await codexManagedServerStatus(home:home)
                    guard epoch==codexAccountTransitionEpoch,!Task.isCancelled else{return}
                    let result=status.canPrepare ? try await prepareCodexManagedServer(home:home):status
                    guard epoch==codexAccountTransitionEpoch,!Task.isCancelled else{return}
                    if result.phase == .running {codexAttachmentHomes.insert(home)}
                    else {codexAccountTransitionNotice=result.detail}
                } catch is CancellationError {return}
                catch {if epoch==codexAccountTransitionEpoch {codexAccountTransitionNotice="관리형 Codex 서버 자동 준비를 완료하지 못했습니다. 계정·로그인에서 연결을 다시 확인해주세요."}}
            }
        } catch { /* Retry discovery before reserving a start. */ }
        for home in codexAttachmentHomes.sorted() {await attachStandaloneCodexSessions(home:home)}
    }
    private func identifyStandaloneCodex(_ original:AgentSession,home:String,adapter:ScreenHostAdapter,allowWorking:Bool=false,authorized:()->Bool) async throws->String? {
        guard let host = ScreenHost(kind: original.terminal) else { return nil }
        let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,jobPIDs:[original.pid],sourcePID:original.pid,sourceStarted:original.started)
        func read() async throws->String {
            guard authorized() else{throw CancellationError()}
            let result=try await adapter.readForValidation([target], host: host)
            guard authorized(),result.failures.isEmpty,result.screens.count==1,let raw=result.screens.first?.contents else{throw AppError.message("원본 화면을 확인하지 못했습니다.")}
            return raw
        }
        let key="codexStatusIdentity:"+original.id,before=try await read()
        guard CodexGoalScreen.ready(before) || allowWorking && CodexGoalScreen.workingReady(before) else{return nil}
        var proof:CodexStatusIdentity
        let existing=store.value(key).flatMap{$0.data(using:.utf8)}.flatMap{try? JSONDecoder().decode(CodexStatusIdentity.self,from:$0)}
        if let existing,existing.threadID==nil {
            // An uncertain delivery is observed, never repeated after restart.
            proof=existing
        } else {
            if let existing,let thread=existing.threadID,existing.matches(before,thread:thread) {return thread}
            // A completed read may be refreshed after work changes the frame.
            try await Task.sleep(for:.milliseconds(350))
            let after=try await read()
            guard authorized(),after==before || allowWorking && CodexGoalScreen.workingReady(after) else{return nil}
            proof=CodexStatusIdentity(screen:after)
            try store.set(key,String(decoding:JSONEncoder().encode(proof),as:UTF8.self))
            let delivered=try await Task.detached(priority:.utility){try adapter.input(target,after,.codex,.init(kind:.message,text:"/status"))}.value
            guard delivered == .sent else{try store.set(key,"");return nil}
        }
        for _ in 0..<20 {
            guard authorized(),Date().timeIntervalSince(proof.requested)<120 else{return nil}
            let raw=try await read()
            if (CodexGoalScreen.ready(raw) || allowWorking && CodexGoalScreen.workingReady(raw)),proof.identify(raw) {
                try store.set(key,String(decoding:JSONEncoder().encode(proof),as:UTF8.self));return proof.threadID
            }
            try await Task.sleep(for:.milliseconds(200))
        }
        return nil
    }
    private func saveCodexSessionAttachment(_ state:CodexSessionAttachment) throws {
        let previous=codexSessionAttachments[state.context.session.id]
        var states=codexSessionAttachments;states[state.context.session.id]=state
        try store.set("codexSessionAttachments",String(decoding:JSONEncoder().encode(states),as:UTF8.self))
        codexSessionAttachments=states;codexSessionAttachmentNotice=state.detail
        if previous?.phase != state.phase || state.phase == .review && previous?.detail != state.detail {
            _ = log(AuditEvent(sessionID:state.context.session.id,summary:"Codex 세션 서버 연결",
                outcome:"["+state.phase.rawValue+"] "+state.detail,source:"세션 재연결",context:AuditContext(session:state.context.session)))
        }
    }
    /// Idle standalone conversations move sequentially through their own shell.
    /// Active work, Goals, questions and drafts wait without being discarded.
    func attachStandaloneCodexSessions(home:String,sessionIDs:Set<String>?=nil) async {
        guard CodexFeatureSupport.canAttachOpenStandaloneSessions else {
            codexAttachmentHomes.remove(home);codexSessionAttachmentNotice=CodexFeatureSupport.standaloneAttachmentUnavailable;return
        }
        await attachOfficialStandaloneCodexSessions(home:home,sessionIDs:sessionIDs)
    }
    /// Automatic enrollment waits for a fresh empty idle composer. Explicit
    /// moves use the same coordinator and can quiesce active work themselves.
    func attachOfficialStandaloneCodexSessions(home:String,sessionIDs:Set<String>?=nil,allowActive:Bool=false) async {
        guard !Task.isCancelled,!snapshot.paused,!remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive,
              officialAttachmentHomes.insert(home).inserted else{return}
        defer{officialAttachmentHomes.remove(home)}
        if sessionIDs==nil,(try? codexIndependentLoginStore.requiresStandalone(home:home))==true{return}
        do {
            let reader=processReader
            let rows=try await Task.detached(priority:.utility){try reader()}.value
            let connected=try await codexAccountTargetReader(rows)
            let connectedIDs=Set(connected.flatMap{$0.witnesses.map{"process:\($0.pid):\($0.started)"}})
            officialAttachmentRetryAfter=officialAttachmentRetryAfter.filter{key,_ in rows.contains(where:{$0.key==key})}
            let candidates=sessions.values.filter{$0.agent == .codex && $0.phase != .ended && !connectedIDs.contains($0.id) && (sessionIDs?.contains($0.id) ?? true)}.sorted{$0.pid<$1.pid}
            for original in candidates {
                guard !Task.isCancelled,!remoteInputStopped,!snapshot.paused else{return}
                guard (allowActive || Date()>=(officialAttachmentRetryAfter[original.id] ?? .distantPast)),!userInputHasPriority(original.id),
                      !automaticInputBusy(original.id),!codexAccountInputHeld(original.id),!original.pendingInTerminal,!original.needsReview,
                      let process=rows.first(where:{$0.key==original.id && $0.isForeground}),
                      let host=ScreenHost(kind:original.terminal),screenConnections[host]?.enabled==true,screenAdapters[host]?.restart != nil else{continue}
                let environment=ProcessEnvironment.read(process,names:["HOME","CODEX_HOME"])
                guard let selected=environment?["CODEX_HOME"] ?? environment?["HOME"].map({$0+"/.codex"}),
                      (try? CodexAccountTransitionTarget.canonicalHome(selected))==home else{continue}
                officialAttachmentRetryAfter[original.id]=Date().addingTimeInterval(30)
                let frame=try await remoteTerminal(sessionID:original.id,realtime:true,textOnly:true, requireFresh: true)
                guard (allowActive || ActivityDetector.detect(frame.screen,agent:.codex).phase == .idle),CodexStatusIdentity.canQuery(frame.screen) else {
                    codexAttachmentWaitReasons[original.id]="빈 입력창을 확인한 뒤 연결합니다. 작성 중인 입력·질문은 유지됩니다."
                    continue
                }
                let plan=try await prepareStandaloneCodexCohortMove(sessionID:original.id,destinationHome:home,automaticEnrollment:!allowActive)
                guard let id=UUID(uuidString:plan.id) else{throw AppError.message("자동 연결 요청의 식별자를 확인하지 못했습니다.")}
                let context=try cohortContext(id)
                if !allowActive && (context.originalGoals.values.contains(where:{$0.status == .active}) || context.scope.contains(where:{$0.active})) {
                    try cancelCodexSessionMove(id:plan.id)
                    codexAttachmentWaitReasons[original.id]="기존 Goal·하위 작업 유지 중 · 완료 후 자동 연결합니다. 세션 ID 조회와 명시적인 그룹 이동은 사용할 수 있습니다."
                    continue
                }
                let result=try await performCodexSessionMove(id:plan.id)
                if result.phase != .connected {codexSessionAttachmentNotice=result.detail}
                codexAttachmentWaitReasons.removeValue(forKey:original.id)
            }
        }catch is CancellationError {return}
        catch {codexSessionAttachmentNotice="공식 Codex 세션 연결 확인 필요: "+String(error.localizedDescription.prefix(240))}
    }
    private func attachLegacyStandaloneCodexSessions(home:String,sessionIDs:Set<String>?=nil) async {
        // The original-runtime flag must never enable the retired private IPC.
        guard CodexFeatureSupport.canUsePrivateSessionAttachment else {
            codexAttachmentHomes.remove(home)
            codexSessionAttachmentNotice=CodexFeatureSupport.standaloneAttachmentUnavailable
            return
        }
        guard !Task.isCancelled,!snapshot.paused,!remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else{return}
        if sessionIDs==nil,(try? codexIndependentLoginStore.contains(home:home))==true {return}
        let epoch=codexAccountTransitionEpoch,reader=processReader
        codexAccountTransitionBusy=true
        defer {if epoch==codexAccountTransitionEpoch {codexAccountTransitionBusy=false};codexAttachmentActiveIDs.removeAll()}
        func authorized(_ id:String)->Bool {
            !Task.isCancelled && epoch==codexAccountTransitionEpoch && !remoteInputStopped && !snapshot.paused && !nativeUserInputHasPriority(id) && !remoteUserInputHasPriority(id)
        }
        do {
            guard try await codexManagedServerStatus(home:home).phase == .running else{return}
            var live=try await Task.detached(priority:.utility){try reader()}.value
            let connected=try await codexAccountTargetReader(live)
            let connectedIDs=Set(connected.flatMap{$0.witnesses.map{"process:\($0.pid):\($0.started)"}})
            var waiting=0,waitDetails:[String]=[]
            codexAttachmentWaitReasons=codexAttachmentWaitReasons.filter{key,_ in live.contains(where:{$0.key==key}) && !connectedIDs.contains(key)}
            func wait(_ session:AgentSession,_ reason:String) {
                waiting+=1;codexAttachmentWaitReasons[session.id]=reason
                waitDetails.append("• "+session.project+" · "+session.tty.replacingOccurrences(of:"/dev/",with:"")+": "+reason)
            }
            for original in snapshot.sessions.filter({$0.agent == .codex && $0.phase != .ended && !connectedIDs.contains($0.id)
                && (sessionIDs?.contains($0.id) ?? true)}).sorted(by:{$0.pid<$1.pid}) {
                let id=original.id,explicit=codexAttachmentToolHostGrants[home]?[original.id] != nil,approvedToolHosts=codexAttachmentToolHostGrants[home]?[original.id] ?? []
                guard authorized(id) else{return}
                guard codexSessionAttachments[id]==nil else{continue}
                guard let host=ScreenHost(kind:original.terminal),[ScreenHost.terminal,.iterm,.pty].contains(host),screenConnections[host]?.enabled == true,
                      screenAdapters[host]?.restart != nil else{wait(original,"Terminal·iTerm 화면 연결 필요 · Mac 연결 설정에서 연결해주세요");continue}
                var selectedIdle=false
                if sessionIDs?.contains(id)==true,original.phase == .unknown,let adapter=screenAdapters[host] {
                    let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,jobPIDs:[original.pid],sourcePID:original.pid,sourceStarted:original.started)
                    let observed=try await adapter.readForValidation([target], host: host)
                    selectedIdle=observed.failures.isEmpty && observed.screens.count==1 && observed.screens.first.map{CodexGoalScreen.ready($0.contents)}==true
                }
                guard (original.phase == .idle || selectedIdle || explicit && (original.phase == .working || original.phase == .unknown)),!original.pendingInTerminal,!original.needsReview else {
                    let reason=original.phase == .working ? "작업 실행 중 · 완료 후 자동 연결":original.phase == .unknown ? "터미널 입력 대기 화면 확인 중":original.phase == .input ? "작성 중인 입력·질문 유지":"승인·질문 응답 대기"
                    wait(original,reason);continue
                }
                guard let process=live.first(where:{$0.key==id && $0.agent == .codex && "/dev/"+$0.tty==original.tty}),process.isForeground,
                      let executable=CodexServerLocation.executable(process) else {wait(original,"원본 실행 정보 확인 필요");continue}
                let parents=ProcessDiscovery.ancestors(of:process.parent,byPID:ProcessDiscovery.index(live))
                let originalShell=parents.first(where:{$0.tty==process.tty && SessionExitRecovery.isShell($0)})
                let login=originalShell==nil ? parents.first(where:{$0.pid==process.parent && $0.tty==process.tty && ($0.executable as NSString).lastPathComponent=="login"}):nil
                guard let shell=originalShell ?? login else{wait(original,"원본 셸·직접 실행 login 확인 필요");continue}
                if login != nil,host != .terminal || screenAdapters[host]?.replacementShell==nil || screenAdapters[host]?.replacementShellValid==nil {wait(original,"셸 없는 실행 · 같은 창의 복구 탭 준비 필요");continue}
                let location=try? await Task.detached(priority:.utility){try CodexThreadLocation.locate(paths:ProcessOpenFiles.codexRolloutPaths(pid:process.pid,expectedStart:process.started))}.value
                var threadID:String?
                if let location,try CodexAccountTransitionTarget.canonicalHome(URL(fileURLWithPath:location.database).deletingLastPathComponent().path)==home {threadID=location.threadID}
                else {
                    guard let selected=try? await CodexReplyTransport.selectedQueueTarget(original),selected.home==home else{wait(original,"실행 중인 Codex의 설정 홈 확인 필요");continue}
                    guard (explicit && original.phase == .working || !CodexSessionAttachment.hasIndependentChildWork(process:process,records:live,authorizedToolHosts:approvedToolHosts)),let adapter=screenAdapters[host] else{wait(original,"하위 작업 완료 대기");continue}
                    codexAttachmentActiveIDs.insert(id)
                    threadID=try await identifyStandaloneCodex(original,home:home,adapter:adapter,allowWorking:explicit,authorized:{authorized(id)})
                    codexAttachmentActiveIDs.remove(id)
                }
                guard authorized(id),let threadID else{wait(original,"현재 대화의 상태 카드 확인 대기");continue}
                let goal=try await Task.detached(priority:.utility){try CodexSessionAttachment.goalIfPresent(home:home,threadID:threadID)}.value
                guard goal?.status != .active || explicit else {wait(original,"활성 Goal · 완료 후 자동 연결");continue}
                guard original.phase == .idle || selectedIdle || goal?.status == .active || explicit && goal?.status == .paused else{wait(original,"실행 중 작업 유지 · Goal 확인 필요");continue}
                var context=SessionExitRecovery(session:original,process:process,shell:shell,conversationID:threadID)
                context.executable=executable
                context.codexLaunch=try await Task.detached(priority:.utility){try CodexSessionLaunch.capture(process)}.value
                var attachment=CodexSessionAttachment(context:context,home:home,originalLogin:login,authorizedToolHosts:approvedToolHosts)
                if goal?.status == .paused {attachment.pausedGoal=goal}
                if goal?.status == .active {attachment.goalBeforePause=goal;attachment.phase = .needsPause}
                try saveCodexSessionAttachment(attachment)
            }
            for savedState in codexSessionAttachments.values.filter({$0.home==home && ![.connected,.review].contains($0.phase)
                && (sessionIDs?.contains($0.context.session.id) ?? true)}).sorted(by:{$0.context.session.pid<$1.context.session.pid}) {
                var updatedState=savedState
                if updatedState.context.codexLaunch==nil,![.launchReserved,.verifying].contains(updatedState.phase) {
                    let savedContext=updatedState.context
                    updatedState.context.codexLaunch=try await Task.detached(priority:.utility) {
                        try CodexSessionLaunch.forAttachment(savedContext,home:home,records:reader())
                    }.value
                    try saveCodexSessionAttachment(updatedState)
                }
                let state=updatedState
                let context=state.context,original=context.session,id=original.id
                if state.phase == .needsPause,codexAttachmentToolHostGrants[home]?[id]==nil {wait(original,"Goal 일시정지·재연결 직접 요청 대기");continue}
                guard authorized(id),let host=ScreenHost(kind:original.terminal),screenConnections[host]?.enabled==true,let adapter=screenAdapters[host],let restart=adapter.restart else{return}
                let resolveRuntime=codexAttachmentRuntime
                let preflight:[CodexSessionAttachment.Phase] = [.needsPause,.needsTab,.ready]
                if preflight.contains(state.phase) {
                    guard let launchIdentity=context.codexLaunch else{throw AppError.message("원래 Codex 실행 환경을 확인하지 못했습니다.")}
                    _ = try await resolveRuntime(launchIdentity,home,.server)
                }
                codexAttachmentActiveIDs.insert(id)
                let frozenIdentity=state.phase == .needsPause && host == .terminal ? try? TTYInputIdentity.capture(pid:original.pid):nil
                let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,jobPIDs:[original.pid],sourcePID:original.pid,sourceStarted:original.started,sourceIdentity:frozenIdentity)
                func cleanupFinished(_ records:[ProcessRecord])->Bool {
                    let witnesses=state.toolHostShutdownWitnesses ?? state.authorizedToolHosts ?? []
                    return !witnesses.contains {host in records.contains(where:{$0.key==host.key})}
                }
                func screen(_ target:ScreenTarget) async throws->String {
                    guard authorized(id) else{throw CancellationError()}
                    let result=try await adapter.readForValidation([target], host: host)
                    guard authorized(id),result.failures.isEmpty,result.screens.count==1,let raw=result.screens.first?.contents else{throw AppError.message("원본 터미널 화면을 확인하지 못했습니다.")}
                    return raw
                }
                if state.phase == .ready || state.phase == .needsTab {
                    let raw=try await screen(target)
                    if state.pausedGoal != nil,CodexGoalScreen.ready(raw) {self.receiveHostScreen(sessionID:id,raw:raw,host:host)}
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard (sessions[id]?.phase == .idle || state.pausedGoal != nil || sessionIDs?.contains(id)==true && sessions[id]?.phase == .unknown),sessions[id]?.needsReview == false,
                          let process=current.first(where:{$0.key==id}),!CodexSessionAttachment.hasIndependentChildWork(process:process,records:current,authorizedToolHosts:state.authorizedToolHosts ?? []),
                          CodexGoalScreen.ready(raw) else {
                        codexSessionAttachmentNotice="기존 작업·질문·초안·하위 작업이 끝날 때까지 같은 창에서 연결을 기다립니다."
                        codexAttachmentActiveIDs.remove(id);continue
                    }
                }
                let services=CodexSessionAttachmentServices(exit:{
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard authorized(id),let process=current.first(where:{$0.key==id && "/dev/"+$0.tty==original.tty && $0.isForeground}),
                          current.contains(where:{$0.key==context.shell.key}),(self.sessions[id]?.phase == .idle || state.pausedGoal != nil || sessionIDs?.contains(id)==true && self.sessions[id]?.phase == .unknown),self.sessions[id]?.needsReview == false,
                          CodexServerLocation.executable(process)==context.executable,
                          CodexServerLocation.connectedHome(pid:process.pid,hints:[home])==nil else{throw AppError.message("원래 실행이나 입력 상태가 바뀌어 종료하지 않았습니다.")}
                    guard !CodexSessionAttachment.hasIndependentChildWork(process:process,records:current,authorizedToolHosts:state.authorizedToolHosts ?? []) else{throw AppError.message("분리된 하위 작업이 있어 자동 연결을 보류했습니다.")}
                    if let login=state.originalLogin {
                        guard process.parent==login.pid,current.contains(where:{$0==login}),SessionExitRecovery.foregroundShell(in:current,tty:context.shell.tty)?.key==context.shell.key,
                              let validate=adapter.replacementShellValid else{throw AppError.message("복구 셸이나 원래 login 실행이 바뀌었습니다.")}
                        let sameWindow=try await Task.detached(priority:.utility){try validate(target,context.shell)}.value
                        guard sameWindow else{throw AppError.message("복구 탭이 원래 창과 같은 창이 아닙니다.")}
                        let replacementTarget=ScreenTarget(tty:"/dev/"+context.shell.tty,jobPIDs:[context.shell.pid],sourcePID:context.shell.pid,sourceStarted:context.shell.started)
                        guard context.shell.isForeground,SessionExitRecovery.emptyShellPrompt(try await screen(replacementTarget)) else{throw AppError.message("복구 탭에 다른 작업·입력이 있어 원래 Codex를 종료하지 않았습니다.")}
                    }
                    let files=try ProcessOpenFiles.codexRolloutPaths(pid:process.pid,expectedStart:process.started)
                    if state.replacesTab || state.pausedGoal != nil,files.isEmpty {
                        let identified=try await self.identifyStandaloneCodex(original,home:home,adapter:adapter,authorized:{authorized(id)})
                        guard identified==context.conversationID else{throw AppError.message("탭 준비 뒤 원래 대화가 바뀌었습니다.")}
                    }
                    let before=try await screen(target)
                    if let location=try? CodexThreadLocation.locate(paths:files) {
                        guard location.threadID==context.conversationID else{throw AppError.message("원래 대화가 바뀌었습니다.")}
                    } else {
                        guard let thread=context.conversationID,let saved=self.store.value("codexStatusIdentity:"+id),let data=saved.data(using:.utf8),
                              let proof=try? JSONDecoder().decode(CodexStatusIdentity.self,from:data),proof.matches(before,thread:thread),
                              try await CodexReplyTransport.selectedQueueTarget(original).home==home else{throw AppError.message("현재 대화 상태가 바뀌어 종료하지 않았습니다.")}
                        let matches=try await Task.detached(priority:.utility){
                            let result=try CodexQueueConnection(home:home).request("thread/read",["threadId":thread,"includeTurns":false])
                            guard let row=result["thread"] as? JSONObject else{return false}
                            return row["id"] as? String==thread && (row["cwd"] as? String).map{URL(fileURLWithPath:$0).resolvingSymlinksInPath().path}==URL(fileURLWithPath:original.cwd).resolvingSymlinksInPath().path
                                && (row["parentThreadId"] == nil || row["parentThreadId"] is NSNull)
                                && row["ephemeral"] as? Bool==false && row["source"] is String
                                && (row["source"] as? String=="cli" || row["threadSource"] as? String=="user")
                        }.value
                        guard matches else{throw AppError.message("원래 대화와 서버의 기록이 일치하지 않습니다.")}
                    }
                    guard CodexGoalScreen.ready(before) else{throw AppError.message("작업·질문·초안이 끝난 빈 입력창을 기다립니다.")}
                    try await Task.sleep(for:.milliseconds(350))
                    guard try await screen(target)==before else{throw AppError.message("사람 입력이나 화면 변경으로 자동 연결을 보류했습니다.")}
                    guard let thread=context.conversationID else{throw AppError.message("원래 대화 ID를 확인하지 못했습니다.")}
                    let goal=try await Task.detached(priority:.utility){try CodexSessionAttachment.goalIfPresent(home:home,threadID:thread)}.value
                    guard goal?.status != .active,state.pausedGoal==nil || goal?.revision==state.pausedGoal?.revision else{throw AppError.message("Goal 상태가 바뀌어 자동 연결을 보류했습니다.")}
                    _ = try await Task.detached(priority:.utility){try CodexQueueConnection(home:home).peerProcessID()}.value
                    guard try await screen(target)==before else{throw AppError.message("서버 확인 중 화면이 바뀌어 종료하지 않았습니다.")}
                    guard self.log(AuditEvent(sessionID:id,summary:"기존 Codex 서버 연결",outcome:state.authorizedToolHosts?.isEmpty == false ? "사용자 재연결 요청 · 확인한 도구 호스트 정리를 포함한 정상 종료 예약":"같은 창·대화 연결을 위한 종료 요청 예약",source:host.title,context:AuditContext(session:original))) else{throw AppError.message("연결 기록을 저장하지 못했습니다.")}
                    return try await Task.detached(priority:.utility){try adapter.input(target,before,.codex,.init(kind:.message,text:"/exit")) == .sent}.value
                },shellReady:{
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard authorized(id),cleanupFinished(current),let shell=context.verifiedShell(in:current) else{return false}
                    let source=ScreenTarget(tty:"/dev/"+shell.tty,handle:state.replacesTab ? nil:original.screenHandle,jobPIDs:[shell.pid],sourcePID:shell.pid,sourceStarted:shell.started)
                    return SessionExitRecovery.emptyShellPrompt(try await screen(source))
                },launch:{
                    guard let launchIdentity=context.codexLaunch else{throw AppError.message("원래 Codex 실행 환경을 확인하지 못했습니다.")}
                    let cli=try await resolveRuntime(launchIdentity,home,.server)
                    let command=try state.command(using:cli)
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard authorized(id),cleanupFinished(current),let shell=context.verifiedShell(in:current) else{throw AppError.message("원래 셸·실행 파일·대화를 확인하지 못했습니다.")}
                    let source=ScreenTarget(tty:"/dev/"+shell.tty,handle:state.replacesTab ? nil:original.screenHandle,jobPIDs:[shell.pid],sourcePID:shell.pid,sourceStarted:shell.started)
                    let before=try await screen(source)
                    guard SessionExitRecovery.emptyShellPrompt(before) else{throw AppError.message("셸 입력창이 비어 있지 않습니다.")}
                    try cli.verifyUnchanged()
                    return try await Task.detached(priority:.utility){try restart(source,before,command) == .sent}.value
                },verify:{
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    let candidates=current.filter{$0.agent == .codex && $0.tty==context.shell.tty && $0.key != id && ProcessDiscovery.ancestors(of:$0.parent,byPID:ProcessDiscovery.index(current)).contains(where:{$0.key==context.shell.key})}
                    guard authorized(id),cleanupFinished(current),candidates.count==1,let next=candidates.first,CodexServerLocation.connectedHome(pid:next.pid,hints:[home])==home,let thread=context.conversationID else{return false}
                    let loaded=try await Task.detached(priority:.utility){
                        let result=try CodexQueueConnection(home:home).request("thread/read",["threadId":thread,"includeTurns":false])
                        guard let row=result["thread"] as? JSONObject else{return false}
                        return row["id"] as? String==thread && CodexQueueTransport.isLoadedRoot(row,cwd:original.cwd)
                    }.value
                    guard loaded else{return false}
                    self.sessions[next.key]?.automatic=original.automatic
                    try self.store.set("automatic:"+next.key,original.automatic ? "true":"false")
                    return true
                },prepareReplacement:{
                    guard authorized(id),let prepare=adapter.replacementShell else{throw AppError.message("원래 창의 복구 탭 준비를 지원하지 않습니다.")}
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard let process=current.first(where:{$0.key==id && $0.isForeground}),!CodexSessionAttachment.hasIndependentChildWork(process:process,records:current,authorizedToolHosts:state.authorizedToolHosts ?? []),
                          CodexGoalScreen.ready(try await screen(target)) else{throw AppError.message("원래 작업·질문·입력이 끝나기를 기다립니다.")}
                    return try await Task.detached(priority:.utility){try prepare(target)}.value
                },pause:{
                    guard authorized(id),self.codexAttachmentToolHostGrants[home]?[id] != nil,let expected=state.goalBeforePause,let thread=context.conversationID else{throw CancellationError()}
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard current.contains(where:{$0.key==id && $0.isForeground && "/dev/"+$0.tty==original.tty}),try await CodexReplyTransport.selectedQueueTarget(original).home==home else{throw AppError.message("원본 실행·홈·하위 작업이 바뀌어 Goal을 중단하지 않았습니다.")}
                    guard try CodexSessionAttachment.goalIfPresent(home:home,threadID:thread)?.revision==expected.revision else{throw AppError.message("원래 Goal이 바뀌어 중단하지 않았습니다.")}
                    let before=try await screen(target),working=CodexGoalScreen.workingReady(before)
                    let files=try ProcessOpenFiles.codexRolloutPaths(pid:original.pid,expectedStart:original.started)
                    if let location=try? CodexThreadLocation.locate(paths:files) {
                        guard location.threadID==thread else{throw AppError.message("원래 대화가 바뀌어 Goal을 중단하지 않았습니다.")}
                    } else {
                        guard let saved=self.store.value("codexStatusIdentity:"+id),let data=saved.data(using:.utf8),let proof=try? JSONDecoder().decode(CodexStatusIdentity.self,from:data),proof.threadID==thread,
                              proof.matches(before,thread:thread) || working && Date().timeIntervalSince(proof.requested)<120 && proof.freshThread(in:before)==thread else{throw AppError.message("Goal 중단 전 대화 화면이 바뀌었습니다.")}
                    }
                    if working,host == .terminal {
                        guard target.sourceIdentity != nil,adapter.goalInterrupt != nil || self.terminalInputAvailable() else{throw RemoteHTTPError(409,"Mac 연결 설정의 직접 입력 연결과 원본 Codex 신원을 확인해주세요.",diagnostics:["delivery":"not_started"])}
                    }
                    guard working || CodexGoalScreen.ready(before),!RemoteMessageReadiness.hasMenu(before,agent:.codex),CodexProgressScreen.emptyComposer(before) else{throw AppError.message("질문·초안·입력을 유지하고 Goal 중단을 보류했습니다.")}
                    guard self.log(AuditEvent(sessionID:id,summary:"기존 Codex Goal 서버 연결",outcome:"사용자 재연결 요청 · 원래 Goal 일시정지·중단 예약",source:host.title,context:AuditContext(session:original))) else{throw AppError.message("Goal 중단 기록을 저장하지 못했습니다.")}
                    return try await Task.detached(priority:.utility){
                        if working,let interrupt=adapter.goalInterrupt {return try interrupt(target,before) == .sent}
                        return try adapter.input(target,before,.codex,.init(kind:working ? .escape:.submit,text:working ? "":"/goal pause")) == .sent
                    }.value
                },pauseReady:{
                    guard authorized(id),let before=state.goalBeforePause,let thread=context.conversationID else{throw CancellationError()}
                    let current=try await Task.detached(priority:.utility){try reader()}.value
                    guard current.contains(where:{$0.key==id && $0.isForeground}),let goal=try CodexSessionAttachment.goalIfPresent(home:home,threadID:thread),goal.status == .paused,goal.instanceID==before.instanceID,goal.createdAt==before.createdAt,goal.objective==before.objective,goal.tokenBudget==before.tokenBudget else{return nil}
                    let raw=try await screen(target)
                    guard CodexGoalScreen.ready(raw) else{return nil}
                    self.receiveHostScreen(sessionID:id,raw:raw,host:host)
                    return goal
                })
                _ = try await services.advance(state,save:{try self.saveCodexSessionAttachment($0)})
                codexAttachmentActiveIDs.remove(id)
                if codexSessionAttachments[id]?.phase != .connected {break}
                if var connected=self.codexSessionAttachments[id],let goal=connected.goalBeforePause {
                    let rows=try await Task.detached(priority:.utility){try reader()}.value
                    let targets=try await self.codexAccountTargetReader(rows)
                    guard let target=targets.first(where:{$0.home==home}) else{throw AppError.message("Goal 연결 뒤 서버 확인을 기다립니다.")}
                    let observed=try await self.codexAccountTransitionServices.observe(target)
                    guard var stopped=observed.threads.first(where:{$0.id==context.conversationID}),!stopped.active,stopped.blocker==nil,stopped.goal?.revision==connected.pausedGoal?.revision else{throw AppError.message("연결 뒤 원래 Goal·실행 차례를 확인하지 못했습니다. Goal은 일시정지로 유지합니다.")}
                    stopped.goal=goal;connected.stoppedThread=stopped;try self.saveCodexSessionAttachment(connected)
                }
                live=try await Task.detached(priority:.utility){try reader()}.value
            }
            // This notice is global: a later healthy home must not erase
            // another home's still-live blocker. Preserve the journal itself.
            let review=RemoteDiagnostics.currentReviews(Array(codexSessionAttachments.values),records:live).sorted{$0.context.session.pid<$1.context.session.pid}
            let progress=codexSessionAttachments.values.filter{$0.phase != .review && $0.phase != .connected && RemoteDiagnostics.isCurrent($0,records:live)}.sorted{$0.context.session.pid<$1.context.session.pid}
            let pending=codexAttachmentWaitReasons.filter{key,_ in live.contains(where:{$0.key==key}) && !connectedIDs.contains(key)}.sorted{$0.key<$1.key}
            if let first=review.first {codexSessionAttachmentNotice="기존 세션 \(review.count)개 확인 필요 · PID \(first.context.session.pid): "+first.detail}
            else if let first=progress.first {codexSessionAttachmentNotice="기존 세션 \(progress.count)개 연결 중 · PID \(first.context.session.pid): "+first.detail}
            else if !pending.isEmpty {
                let details=pending.map {id,reason in
                    guard let session=snapshot.sessions.first(where:{$0.id==id}) else{return "• "+reason}
                    return "• "+session.project+" · "+session.tty.replacingOccurrences(of:"/dev/",with:"")+": "+reason
                }
                codexSessionAttachmentNotice="기존 세션 \(pending.count)개 연결 대기\n"+details.joined(separator:"\n")
            } else {codexSessionAttachmentNotice=nil}
        } catch {codexSessionAttachmentNotice="기존 세션 자동 연결 보류: "+String(error.localizedDescription.prefix(240))}
    }
    /// Returns a bounded, allowlisted diagnostic report. Collection never starts
    /// a daemon, sends terminal input, reads auth files or changes a Goal.
    public func diagnostics(nodeID:String?=nil,name:String?=nil) async -> JSONObject {
        let journal = Array(codexSessionAttachments.values), eventCopy = snapshot.events
        let reader = processReader, targetReader = codexAccountTargetReader, services = codexManagedServerServices
        let getEnvironment = diagnosticEnvironment, originalSessions = snapshot.sessions
        var failures: [String] = [], rows: [ProcessRecord]?, targets: [CodexAccountTransitionTarget]?
        do { rows = try await Task.detached(priority: .utility) { try reader() }.value }
        catch { failures.append("프로세스 목록을 읽지 못했습니다. 원본 실행은 확인 불가로 표시합니다.") }
        let records = rows ?? [], byPID = ProcessDiscovery.index(records)
        let inputs = originalSessions.compactMap { session -> (AgentSession, ProcessRecord)? in
            guard session.phase != .ended, session.agent != .shell, !isBackgroundGroupSession(session),
                  let row = byPID[session.pid], row.key == session.id, row.agent == session.agent, "/dev/" + row.tty == session.tty else { return nil }
            return (session, row)
        }
        let active = Set(inputs.map { $0.0.pid })
        let environments = await Task.detached(priority: .utility) {
            var values: [Int32: [String: String]] = [:]
            for row in records where row.agent == .codex || active.contains(row.pid) {
                values[row.pid] = getEnvironment(row)
            }
            return values
        }.value
        async let metadata = try? collectGroupMetadata(inputs, agySnapshot: agyEvents, priority: .utility, environments: environments,
                                                       shared: true, inventory: byPID)
        if let rows {
            do {
                targets = try await usesLiveDiagnosticTargets
                    ? CodexAccountTransitionTarget.diagnosticTargets(records: rows, environments: environments) : targetReader(rows)
            } catch { failures.append("관리형 서버의 실제 세션 연결 증거를 읽지 못했습니다.") }
        }
        let defaultHome = (try? CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory() + "/.codex")) ?? NSHomeDirectory() + "/.codex"
        var activeHomes = Set((targets ?? []).filter { target in
            target.witnesses.contains { witness in
                guard let process = byPID[witness.pid] else { return false }
                return process.agent == .codex && process.started == witness.started && "/dev/" + process.tty == witness.tty
            }
        }.map(\.home))
        let historical = Set(journal.map(\.home)).union(codexAccountTransitionStates.keys)
        var socketCandidates = Set<String>()
        for row in records where row.agent == .codex {
            guard let home = CodexGroupIdentity.home(environment: environments[row.pid]) else { continue }
            if active.contains(row.pid), !row.tty.isEmpty, row.tty != "??",
               !ProcessDiscovery.ancestors(of: row.parent, byPID: byPID).contains(where: { $0.agent != nil && $0.tty == row.tty }) {
                activeHomes.insert(home)
            } else { socketCandidates.insert(home) }
        }
        // Helpers inherit CODEX_HOME even when the CLI and its server have gone.
        // A live server without an interactive window must answer on its own socket.
        let historicalTemporary = historical.filter(RemoteDiagnostics.isTemporaryHome)
        socketCandidates.formUnion(historicalTemporary)
        socketCandidates.subtract(activeHomes)
        socketCandidates.remove(defaultHome)
        let probes = socketCandidates.filter { CodexQueueConnection.socketPath(home: $0) != nil }
        let known = RemoteDiagnostics.serverHomes(defaultHome: defaultHome, active: activeHomes,
                                                 historical: historical.subtracting(historicalTemporary))
        let unconfirmed = probes.subtracting(known)
        let homes = known + unconfirmed.sorted()
        let selected = Array(homes.prefix(8))
        let inspected = await diagnosticServerReads.collect(homes: selected, records: records, services: services)
        let statuses = inspected.filter { !unconfirmed.contains($0.key) || $0.value.phase == .running }
        if homes.count>8 {failures.append("설정 홈이 많아 처음 8개만 조회했습니다.")}
        let keyboard=TerminalKeyboard.isAvailable,posting=CGPreflightPostEventAccess(),direct=terminalInputAvailable()
        let permissions:[JSONObject]=[
            ["id":"accessibility","label":"손쉬운 사용","state":keyboard ? "ok":"attention","detail":keyboard ? "이 앱의 권한이 허용되어 있습니다.":"원래 창을 검증하는 키보드 입력에는 이 Mac의 승인이 필요합니다."],
            ["id":"event_posting","label":"키 입력 권한","state":posting ? "ok":"attention","detail":posting ? "키 이벤트 게시가 허용되어 있습니다.":"이 앱의 키 이벤트 게시 허용을 확인해주세요."],
            ["id":"direct_input","label":"Terminal 직접 입력","state":direct ? "ok":"unavailable","detail":direct ? "손쉬운 사용 권한으로 원본 터미널에 입력합니다.":"Mac의 손쉬운 사용에서 AutoApprove를 허용해주세요. 별도 입력 서비스를 설치하지 않습니다."]]
        let diagnosticObservations = await metadata.map { diagnosticRows($0, records: byPID, targets: targets ?? []) }
        var report = RemoteDiagnostics.report(nodeID:nodeID ?? store.value("webNodeID") ?? "local",name:name ?? Host.current().localizedName ?? "Mac",sessions:snapshot.sessions,records:rows,targets:targets,observations:diagnosticObservations,servers:statuses,attachments:journal,transitions:codexAccountTransitionStates,events:eventCopy,permissions:permissions,errors:failures)
        report["guardDecisions"] = guardDecisionCounts
        report["monitoringActivity"] = monitoringDiagnostics
        report["inputHeldReasons"] = nativeKeyboardActivity.holdCounts.snapshot
        if let delivery = groupDeliveryCheck(observations: rows == nil ? nil : diagnosticObservations) {
            report["checks"] = ((report["checks"] as? [JSONObject]) ?? []) + [delivery]
            if delivery["state"] as? String == "attention", var summary = report["summary"] as? JSONObject, summary["level"] as? String == "ok" {
                summary["level"] = "attention"; report["summary"] = summary
            }
        }
        return report
    }

    /// Session-group delivery for every agent, Claude included: a member whose first queued message
    /// could not be typed, or that holds a parked message, is reported with the last hold reason.
    private func groupDeliveryCheck(observations: [SessionGroupLiveSession]?) -> JSONObject? {
        guard let groups = try? SessionGroupStore(directory: paths.directory).load(), !groups.isEmpty,
              let box = try? groupMailbox() else { return nil }
        let live = observations ?? []
        var conflicts: [String] = observations == nil ? ["실행 중인 세션 조회 실패"] : []
        var held: [String] = [], pending = 0
        for group in groups {
            let warnings = SessionGroupMatching.identityWarnings(group, live: live)
            conflicts += group.members.compactMap { member in warnings[member.id].map { "\(member.id.uuidString.prefix(8)) · " + $0 } }

            guard let inboxes = try? box.inboxOperations(groupID: group.id) else { continue }
            for member in group.members {
                guard let inbox = inboxes[member.id] else { continue }
                pending += inbox.unacknowledgedCount
                guard inbox.unacknowledgedCount > 0, inbox.headDidNotStart || inbox.hasParkedMessage else { continue }
                let since = inbox.firstPendingAt.map { " · 가장 오래된 메시지 " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
                let role = group.isLeader(member.id) ? "그룹장" : "구성원"
                held.append("\(role) \(member.id.uuidString.prefix(8)): 미전달 \(inbox.unacknowledgedCount)건\(since) · \(inbox.lastDeliveryFailure ?? "사유 미기록")")
            }
        }
        let detail = held.isEmpty ? "그룹 \(groups.count)개 · 수신 미확인 \(pending)건 · 전달이 막힌 구성원 없음"
            : "전달이 막힌 구성원 \(held.count)명 · " + held.prefix(6).joined(separator: " / ") + (held.count > 6 ? " 외 \(held.count - 6)명" : "")
        return ["id": "group_delivery", "label": "세션 그룹 메시지 전달", "state": held.isEmpty && conflicts.isEmpty ? "ok" : "attention",
                "detail": detail + (conflicts.isEmpty ? "" : " · 구성원 연결 확인: " + conflicts.prefix(6).joined(separator: " / "))]
    }
    public func diagnosticCodexAction(_ object:JSONObject,nodeID:String,name:String) async throws -> JSONObject {
        guard let action=object["action"] as? String,let request=object["requestID"] as? String,UUID(uuidString:request) != nil else{throw RemoteHTTPError(400,"진단 요청 ID를 확인해주세요.")}
        if action=="cancel" {
            if codexDiagnostics.status(requestID:request) != nil {return try diagnosticJobObject(codexDiagnostics.cancel(requestID:request))}
            guard var preparation=diagnosticPreparations[request] else{throw RemoteHTTPError(404,"진단 요청을 찾을 수 없습니다.")}
            if preparation.phase=="running" {
                preparation.phase="cancelled";preparation.message="진단 자료 수집을 취소했습니다.";preparation.updatedAt=InternetTimestamp.shared.string(from:Date());diagnosticPreparations[request]=preparation
                if diagnosticCollectingRequest==request {diagnosticPreparationTask?.cancel()}
            }
            return try diagnosticJobObject(preparation)
        }
        guard action=="start",!remoteInputStopped else{throw RemoteHTTPError(400,"지원하지 않는 진단 요청입니다.")}
        guard !agentAccounts.busy else{throw RemoteHTTPError(409,"이 Mac의 로그인이 끝난 뒤 진단을 시작해주세요.",diagnostics:["delivery":"not_started"])}
        let question=object["question"] as? String ?? "",serverID=object["serverID"] as? String ?? ""
        guard question.count<=2000,serverID.count<=64 else{throw RemoteHTTPError(400,"진단 질문은 2,000자 이내로 입력해주세요.")}
        let intent=String(decoding:try JSONSerialization.data(withJSONObject:["question":question,"serverID":serverID],options:.sortedKeys),as:UTF8.self)
        if let previous=diagnosticRequestIntents[request] {
            guard previous==intent else{throw RemoteHTTPError(409,"같은 진단 ID의 요청 내용이 다릅니다.")}
            return try diagnosticCodexStatus(requestID:request)
        }
        guard !codexDiagnostics.busy,diagnosticCollectingRequest==nil else{throw RemoteHTTPError(409,"이 Mac의 다른 진단이 끝난 뒤 시작해주세요.")}
        guard diagnosticRequestIntents.count<256 else{throw RemoteHTTPError(429,"진단 요청 한도에 도달했습니다. 앱을 다시 시작해주세요.")}
        let stamp=InternetTimestamp.shared.string(from:Date())
        let preparation=CodexDiagnosticJob(id:request,phase:"running",startedAt:stamp,updatedAt:stamp,message:"이 Mac의 진단 자료를 수집 중입니다.",result:nil)
        diagnosticRequestIntents[request]=intent;diagnosticPreparations[request]=preparation;latestDiagnosticRequestID=request;diagnosticCollectingRequest=request
        // Reservation is immediately observable. Losing the HTTP reply cannot
        // hide preparation or silently create a second diagnostic child.
        diagnosticPreparationTask=Task { @MainActor [weak self] in
            guard let self else{return}
            defer{if self.diagnosticCollectingRequest==request {self.diagnosticCollectingRequest=nil;self.diagnosticPreparationTask=nil}}
            do {
                let report=await self.diagnostics(nodeID:nodeID,name:name)
                guard !Task.isCancelled,!self.remoteInputStopped,self.diagnosticPreparations[request]?.phase=="running" else{return}
                let reader=self.processReader,records=try await Task.detached(priority:.utility){try reader()}.value
                var allowed=Set<String>()
                for target in (try? await self.codexAccountTargetReader(records)) ?? [] {allowed.insert(target.home)}
                if let home=try? CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory()+"/.codex"){allowed.insert(home)}
                for row in records where row.agent == .codex {
                    if let value=diagnosticEnvironment(row)?["CODEX_HOME"],let home=try? CodexAccountTransitionTarget.canonicalHome(value){allowed.insert(home)}
                }
                let home:String
                if serverID.isEmpty {home=try CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory()+"/.codex")}
                else {guard let matched=allowed.first(where:{RemoteDiagnostics.homeID($0)==serverID}) else{throw RemoteHTTPError(409,"진단 대상 홈이 바뀌었습니다.")};home=matched}
                let executable=records.filter{$0.agent == .codex}.first(where:{(self.diagnosticEnvironment($0)?["CODEX_HOME"] ?? NSHomeDirectory()+"/.codex")==home}).flatMap{CodexServerLocation.executable($0)}
                let data=try JSONSerialization.data(withJSONObject:report,options:.sortedKeys)
                guard !Task.isCancelled,self.diagnosticPreparations[request]?.phase=="running" else{return}
                _ = try self.codexDiagnostics.start(requestID:request,home:home,executable:executable,snapshot:data,question:RemoteDiagnostics.text(question,limit:2000))
            } catch {
                guard var failed=self.diagnosticPreparations[request],failed.phase=="running" else{return}
                failed.phase=Task.isCancelled ? "cancelled":"failed";failed.updatedAt=InternetTimestamp.shared.string(from:Date());failed.message=Task.isCancelled ? "진단 준비를 취소했습니다.":"진단 준비를 완료하지 못했습니다. 상태와 로그인 홈을 새로 확인해주세요.";self.diagnosticPreparations[request]=failed
            }
        }
        return try diagnosticJobObject(preparation)
    }
    private func diagnosticJobObject(_ job:CodexDiagnosticJob?) throws -> JSONObject {
        guard let job else{return ["job":NSNull()]}
        return ["job":try JSONSerialization.jsonObject(with:JSONEncoder().encode(job))]
    }
    public func diagnosticCodexStatus(requestID:String?=nil)throws->JSONObject {
        if let requestID,UUID(uuidString:requestID)==nil {throw RemoteHTTPError(400,"진단 요청 ID가 올바르지 않습니다.")}
        let request=requestID ?? latestDiagnosticRequestID
        return try diagnosticJobObject(codexDiagnostics.status(requestID:request) ?? request.flatMap{diagnosticPreparations[$0]})
    }

    public func codexManagedServerStatus(home:String) async throws ->CodexManagedServerStatus {
        try validateCodexLoginHome(home)
        let reader=processReader
        let records=try await Task.detached(priority:.utility){try reader()}.value
        try Task.checkCancellation()
        let result=try await codexManagedServerServices.inspect(home,records)
        try validateCodexLoginHome(home)
        return result
    }
    public func prepareCodexManagedServer(home:String) async throws ->CodexManagedServerStatus {
        try validateCodexLoginHome(home)
        let selectedHome=home
        guard !remoteInputStopped,!codexAccountTransitionBusy,!codexAccountTransitionHeld,!agentAccounts.codexLoginActive else {
            throw AppError.message(codexAccountControlBlockReason() ?? "현재 연결 상태를 확인해주세요.")
        }
        let epoch=codexAccountTransitionEpoch,reader=processReader
        codexAccountTransitionBusy=true
        defer {if epoch==codexAccountTransitionEpoch {codexAccountTransitionBusy=false;codexManagedServerStartTask=nil}}
        let home=try CodexAccountTransitionTarget.canonicalHome(home)
        let records=try await Task.detached(priority:.utility){try reader()}.value
        try Task.checkCancellation()
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped else{throw CancellationError()}
        try validateCodexLoginHome(selectedHome)
        guard try CodexAccountTransitionTarget.canonicalHome(selectedHome)==home else{throw AppError.message("준비할 로그인 그룹의 홈이 바뀌었습니다.")}
        let services=codexManagedServerServices
        let task=Task {try await services.prepare(home,records)}
        codexManagedServerStartTask=task
        let result=try await withTaskCancellationHandler(operation:{try await task.value},onCancel:{task.cancel()})
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped else{throw CancellationError()}
        try validateCodexLoginHome(selectedHome)
        if result.phase == .running {codexAttachmentHomes.insert(home)}
        return result
    }
    /// Explicitly observational; never calls the account-transition coordinator.
    public func inspectCodexAccount(home:String) async throws ->CodexAccountInspection {
        try Task.checkCancellation()
        guard !remoteInputStopped else{throw CancellationError()}
        let selectedHome=home
        try validateCodexLoginHome(selectedHome)
        let home=try CodexAccountTransitionTarget.canonicalHome(home)
        let scopeEpoch=codexAccountTransitionEpoch
        let readEpoch=codexAccountInspectionEpochs[home] ?? UUID()
        codexAccountInspectionEpochs[home]=readEpoch
        let entry:(id:UUID,task:Task<CodexAccountInspection,Error>)
        if let pending=codexAccountInspectionTasks[home] {entry=pending}
        else {
            let epoch=codexAccountTransitionEpoch
            entry=(UUID(),Task { @MainActor [weak self] in
                guard let self else{throw CancellationError()}
                return try await self.performCodexAccountInspection(home:home,epoch:epoch)
            })
            codexAccountInspectionTasks[home]=entry
        }
        defer {if codexAccountInspectionTasks[home]?.id==entry.id {codexAccountInspectionTasks.removeValue(forKey:home)}}
        let result=try await entry.task.value
        try Task.checkCancellation()
        guard scopeEpoch==codexAccountTransitionEpoch,codexAccountInspectionEpochs[home]==readEpoch,!remoteInputStopped else{throw CancellationError()}
        try validateCodexLoginHome(selectedHome)
        return result
    }
    func invalidateCodexAccountInspection(home:String) {
        codexAccountInspectionEpochs[home]=UUID()
        codexAccountInspectionTasks.removeValue(forKey:home)?.task.cancel()
    }
    private func performCodexAccountInspection(home:String,epoch:UUID) async throws ->CodexAccountInspection {
        try validateCodexLoginHome(home)
        let reader=codexAccountProcessReader,targetReader=codexAccountTargetReader
        let rows=try await Task.detached(priority:.userInitiated){try reader()}.value
        try Task.checkCancellation()
        let targets=try await targetReader(rows)
        let target:CodexAccountTransitionTarget
        if let current=targets.first(where:{$0.home==home}) {target=current}
        else {
            let ordinary=home==(try? CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory()+"/.codex")) || rows.contains {
                $0.agent == .codex && diagnosticEnvironment($0)?["CODEX_HOME"].flatMap{try? CodexAccountTransitionTarget.canonicalHome($0)}==home
            }
            let groups:[CodexLoginGroup]=ordinary ? []:try codexLoginGroupStore.list()
            let independent=ordinary ? false:try codexIndependentLoginStore.contains(home:home)
            guard ordinary
                    || independent || groups.contains(where:{(try? CodexAccountTransitionTarget.canonicalHome($0.home))==home}) else{throw AppError.message("확인할 Codex 홈을 다시 선택해주세요.")}
            target = .init(home:home,executable:groups.isEmpty ? "codex":targets.first?.executable ?? "codex")
        }
        func current(_ value:CodexAccountTransitionTarget,_ records:[ProcessRecord])->Bool {
            value.witnesses.allSatisfy{w in records.contains{$0.pid==w.pid && $0.started==w.started && "/dev/"+$0.tty==w.tty && $0.agent == .codex}}
        }
        guard current(target,rows) else{throw AppError.message("계정 확인 전 세션 연결이 바뀌었습니다.")}
        let result=try await codexAccountInspectionServices.read(target)
        try Task.checkCancellation()
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped,result.home==home,
              result.connectedSessions==target.witnesses.count else{throw CancellationError()}
        let fresh=try await Task.detached(priority:.userInitiated){try reader()}.value
        let live=try await targetReader(fresh)
        try Task.checkCancellation()
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped,current(target,fresh),
              live.first(where:{$0.home==home})==targets.first(where:{$0.home==home}) else{
            throw AppError.message("계정 확인 중 서버·세션 연결이 바뀌었습니다. 다시 확인해주세요.")
        }
        return result
    }
    public func codexSessionAccount(sessionID:String) async throws -> CodexSessionAccount {
        guard let session=sessions[sessionID],session.agent == .codex,session.phase != .ended else {throw AppError.message("실행 중인 Codex 세션을 선택해주세요.")}
        let targets=try await codexLoginTargets()
        guard let target=targets.first(where:{$0.witnesses.contains(where:{$0.pid==session.pid && $0.started==session.started && $0.tty==session.tty})}) else {throw AppError.message(codexAttachmentWaitReasons[sessionID].map{"이 세션은 아직 독립 실행 중입니다. "+$0} ?? "이 세션의 실제 연결 서버를 확인하지 못했습니다.")}
        async let groups=codexLoginGroups()
        async let dedicated=codexIndependentLogins()
        let (identity,server)=try await CodexServerAccountIdentity.read(home:target.home)
        let (names,independent)=try await (groups,dedicated)
        let groupName=names.first(where:{(try? CodexAccountTransitionTarget.canonicalHome($0.home))==target.home})?.name
            ?? independent.first(where:{$0.usesDedicatedServer && (try? CodexAccountTransitionTarget.canonicalHome($0.home))==target.home})?.name
        let connected=await Task.detached(priority:.utility) {
            target.witnesses.filter{CodexServerLocation.connectedHome(pid:$0.pid,hints:[target.home],peerPID:server)==target.home}
        }.value
        guard !Task.isCancelled,!remoteInputStopped,let current=sessions[sessionID],current.pid==session.pid,current.started==session.started,current.phase != .ended,
              connected.contains(where:{$0.pid==session.pid && $0.started==session.started}) else {throw AppError.message("계정 조회 중 세션 연결이 바뀌었습니다. 다시 확인해주세요.")}
        var verified=target;verified.witnesses=connected
        return .init(sessionID:sessionID,target:verified,identity:identity,sharedSessions:connected.count,loginGroupName:groupName,serverPID:server)
    }
    /// Current transport association only. Migration must still acquire native
    /// barriers and establish complete ownership before changing either home.
    func codexNativeRuntime(sessionID:String) async throws ->CodexNativeRuntimePair {
        guard let original=sessions[sessionID],original.agent == .codex,original.phase != .ended else {
            throw AppError.message("실행 중인 Codex 세션을 선택해주세요.")
        }
        let account=try await codexSessionAccount(sessionID:sessionID)
        guard let server=account.serverPID,server>0 else{throw AppError.message("실제 연결 서버를 확인하지 못했습니다.")}
        let clientPIDs=account.target.witnesses.map(\.pid)
        let census=try await CodexNativeRuntimePair.resolveCensus(home:account.target.home,serverPID:server,clientPIDs:clientPIDs)
        guard let runtime=census.first(where:{$0.connection.tuiPeer.pid==UInt32(original.pid)}),
              census.count==clientPIDs.count else{throw AppError.message("이 세션의 창을 전체 app-server 연결 목록에 연결하지 못했습니다.")}
        guard !Task.isCancelled,!remoteInputStopped,let current=sessions[sessionID],
              current.pid==original.pid,current.started==original.started,current.tty==original.tty,current.phase != .ended,
              runtime.connection.tuiPeer.pid==UInt32(original.pid),runtime.connection.serverPeer.pid==UInt32(server) else {
            throw AppError.message("제어 연결을 확인하는 중 원래 세션이나 서버가 바뀌었습니다.")
        }
        return runtime
    }
    public func codexSessionServerLink(sessionID:String) async throws ->CodexSessionServerLink {
        try CodexFeatureSupport.requireConnectionInventory()
        guard let original=sessions[sessionID],original.agent == .codex,original.phase != .ended else {
            throw AppError.message("실행 중인 Codex 세션을 선택해주세요.")
        }
        let account=try await codexSessionAccount(sessionID:sessionID)
        guard let server=account.serverPID,server>0 else{throw AppError.message("세션의 app-server 프로세스를 확인하지 못했습니다.")}
        let clientPIDs=account.target.witnesses.map(\.pid)
        let census=try await CodexNativeRuntimePair.resolveCensus(home:account.target.home,serverPID:server,clientPIDs:clientPIDs)
        guard let runtime=census.first(where:{$0.connection.tuiPeer.pid==UInt32(original.pid)}),
              census.count==clientPIDs.count else{throw AppError.message("이 세션의 창을 전체 app-server 연결 목록에 연결하지 못했습니다.")}
        guard !Task.isCancelled,!remoteInputStopped,let current=sessions[sessionID],
              current.pid==original.pid,current.started==original.started,current.tty==original.tty,
              current.cwd==original.cwd,current.phase != .ended,
              runtime.connection.tuiPeer.pid==UInt32(original.pid),runtime.connection.serverPeer.pid==UInt32(server) else {
            throw AppError.message("연결을 확인하는 동안 세션이나 서버가 바뀌었습니다. 다시 확인해주세요.")
        }
        return .init(sessionID:sessionID,sessionPID:original.pid,serverPID:server,
            serverGeneration:runtime.connection.serverGeneration,connectionID:runtime.connection.connectionID,
            logicalBackendID:runtime.connection.logicalBackendID,clientCount:census.count,
            serverConnectionCount:runtime.connection.serverConnectionIDs.count)
    }
    public func checkCodexAccountTransitions() async {
        guard codexAccountCheckTask==nil,!codexAccountTransitionBusy else{return}
        let epoch=codexAccountTransitionEpoch
        let task=Task { [weak self] in
            guard let self else{return}
            await self.performCodexAccountTransitionCheck(epoch:epoch)
        }
        codexAccountCheckTask=task
        await withTaskCancellationHandler(operation:{await task.value},onCancel:{task.cancel()})
        if epoch==codexAccountTransitionEpoch {
            codexAccountCheckTask=nil
            if codexAccountNativeWakePending {codexAccountNativeWakePending=false;codexAccountTransitionSignal.notify()}
        }
    }
    private func recordCodexLoginRefresh(home:String,id:String) throws {
        guard UUID(uuidString:id) != nil else {throw AppError.message("Codex 로그인 대상을 다시 확인해주세요.")}
        let home=try CodexAccountTransitionTarget.canonicalHome(home)
        var requests=codexAccountLoginRequests;requests[home]=id
        try store.set(Self.codexAccountLoginRequestsKey,String(decoding:JSONEncoder().encode(requests),as:UTF8.self))
        codexAccountLoginRequests=requests
    }
    private func recordNativeCodexLoginRefresh(home:String,id:String) throws {
        guard lastRecordedNativeCodexLoginID != id else{return}
        try recordCodexLoginRefresh(home:home,id:id)
        lastRecordedNativeCodexLoginID = id
    }
    func codexAccountControlBlockReason()->String? {
        if remoteInputStopped {return "앱이 종료 중이어서 새 로그인·전환 요청을 받지 않습니다."}
        if agentAccounts.codexLoginActive {return agentAccounts.nativeCodexLogin?.active == true
            ? "브라우저 로그인이 진행 중입니다. 브라우저에서 로그인을 완료하거나 로그인 취소를 누른 뒤 다시 확인해주세요."
            : "Codex 로그인이 진행 중입니다. 해당 로그인의 완료·취소 상태를 확인해주세요."}
        if let state=codexAccountTransitionStates.sorted(by:{$0.key<$1.key}).first(where:{$0.value.held})?.value {
            return "기존 계정 전환을 확인 중입니다. "+state.detail
        }
        if codexAccountTransitionBusy {return "서버·세션 상태를 확인 중입니다. 현재 확인이 끝나면 다시 시도할 수 있습니다."}
        return nil
    }
    /// Repeated requests join the in-flight inspection, then reconcile its
    /// original journal instead of creating a new login/restart receipt.
    private func joinCodexAccountControl(home:String) async throws->Bool {
        let epoch=codexAccountTransitionEpoch,deadline=Date().addingTimeInterval(20)
        let joinedExisting=codexAccountTransitionStates[home]?.held == true
        while codexAccountTransitionBusy {
            guard !Task.isCancelled,epoch==codexAccountTransitionEpoch,!remoteInputStopped else{throw CancellationError()}
            if agentAccounts.codexLoginActive {throw AppError.message(codexAccountControlBlockReason()!)}
            guard Date()<deadline else{throw AppError.message(codexAccountControlBlockReason() ?? "현재 서버·세션 확인이 끝나기를 기다립니다.")}
            try await Task.sleep(for:.milliseconds(100))
        }
        guard epoch==codexAccountTransitionEpoch,!Task.isCancelled else{throw CancellationError()}
        if remoteInputStopped || agentAccounts.codexLoginActive {throw AppError.message(codexAccountControlBlockReason()!)}
        if joinedExisting || codexAccountTransitionStates[home]?.held == true {
            if codexAccountTransitionStates[home]?.held == true {
                try codexAccountCoordinators[home]?.prioritizeExistingTransition()
                await checkCodexAccountTransitions()
            }
            codexAccountTransitionSignal.notify()
            codexAccountTransitionNotice=codexAccountTransitionStates[home]?.detail
            return true
        }
        return false
    }
    private func revokeUnspentCodexToolHostGrants(home:String) {
        for var state in codexSessionAttachments.values.filter({$0.home==home && [.needsPause,.waitingPause,.needsTab,.ready].contains($0.phase) && ($0.authorizedToolHosts?.isEmpty == false || $0.goalBeforePause != nil)}) {
            state.authorizedToolHosts=nil
            if state.goalBeforePause != nil,state.phase != .needsPause {state.exitNotStarted=true;state.phase = .review;state.detail="재연결 요청이 끝나 남은 Goal 연결을 보류했습니다. 원래 창과 Goal 상태를 확인해주세요. 중단·종료 입력을 반복하지 않습니다."}
            else {state.detail="직접 재연결 요청이 끝나 도구 호스트 정리 허용을 해제했습니다. 자동 연결은 남은 작업이 끝나기를 기다립니다."}
            do {try saveCodexSessionAttachment(state)}
            catch {
                // Revoke in memory even if disk is unavailable. Restoration
                // always drops grants, so the stale disk value cannot re-arm.
                codexSessionAttachments[state.context.session.id]=state
                codexSessionAttachmentNotice="도구 호스트 정리 허용을 해제했습니다. 연결 기록 저장을 확인해주세요."
            }
        }
    }
    public func reconnectCodexLogin(home:String,loginRequestID:String?=nil) async throws {
        // Explicit reconnect first advances standalone-session attachment.
        // Account refresh must wait until an exit/launch has been verified.
        let attachmentHome=try CodexAccountTransitionTarget.canonicalHome(home)
        if let loginRequestID, codexAccountTransitionStates[attachmentHome]?.waitingBeforeRestart == true {
            // Persist one latest receipt per home before joining the existing transition.
            try recordNativeCodexLoginRefresh(home: attachmentHome, id: loginRequestID)
            var failures = codexNativeAttachmentFailures
            if failures.remove(attachmentHome) != nil {
                try store.set("codexNativeAttachmentFailures.v1", String(decoding: JSONEncoder().encode(Array(failures).sorted()), as: UTF8.self))
                codexNativeAttachmentFailures = failures
            }
        }
        if try await joinCodexAccountControl(home:attachmentHome) {return}
        if CodexFeatureSupport.canAttachOpenStandaloneSessions && !CodexFeatureSupport.canUsePrivateSessionAttachment {
            let reader = processReader
            func hasStandaloneClients() async throws -> Bool {
                try await Task.detached(priority: .utility) {
                    try reader().contains { record in
                        guard record.agent == .codex, record.tty != "??" else { return false }
                        let environment = ProcessEnvironment.read(record, names: ["HOME", "CODEX_HOME"])
                        let home = environment?["CODEX_HOME"] ?? environment?["HOME"].map { $0 + "/.codex" }
                        return home.flatMap { try? CodexAccountTransitionTarget.canonicalHome($0) } == attachmentHome &&
                            CodexServerLocation.connectedHome(pid: record.pid, hints: [attachmentHome]) == nil
                    }
                }.value
            }
            let hasStandalone = try await hasStandaloneClients()
            if hasStandalone {
                await attachOfficialStandaloneCodexSessions(home:attachmentHome,allowActive:true)
            }
            let pending=try cohortRestartDriver().active().filter{($0.plan.sourceHome==attachmentHome || $0.plan.destinationHome==attachmentHome) && $0.phase != .captured}
            guard pending.isEmpty else{throw AppError.message("현재 세션의 재연결을 먼저 마쳐주세요. 저장된 복원 단계에서 계속할 수 있습니다.")}
            if hasStandalone, try await hasStandaloneClients() {throw AppError.message("원래 독립 세션의 입력·질문 상태를 확인한 뒤 재연결해주세요. "+(codexSessionAttachmentNotice ?? "기존 실행을 유지했습니다."))}
            try await reconnectCodexManagedLogin(home:attachmentHome,loginRequestID:loginRequestID)
            return
        }
        if !CodexFeatureSupport.canUsePrivateSessionAttachment {
            try await reconnectCodexManagedLogin(home:attachmentHome,loginRequestID:loginRequestID)
            return
        }
        // A signed-out shared server can recover its saved login independently
        // of standalone TUIs. Never stop/migrate unrelated work just to restore
        // the already connected cohort, or bypass a partly executed attachment.
        let recoveryEpoch=codexAccountTransitionEpoch
        let inspection:CodexAccountInspection?
        let recoveryRecords:[ProcessRecord]
        // Reserve lookup before suspending, just like the managed reconnect.
        // Automatic checks and another manual request cannot take ownership
        // while the recovery cohort is being proved.
        codexAccountTransitionBusy=true
        do {
            defer{if recoveryEpoch==codexAccountTransitionEpoch {codexAccountTransitionBusy=false}}
            inspection=try? await inspectCodexAccount(home:attachmentHome)
            let reader=processReader
            recoveryRecords=try await Task.detached(priority:.utility){try reader()}.value
            try Task.checkCancellation()
            guard recoveryEpoch==codexAccountTransitionEpoch,!remoteInputStopped else {throw CancellationError()}
        }
        if let inspection,inspection.comparison == .different,inspection.identity?.authenticated == false,
           inspection.connectedSessions>0,
           !codexSessionAttachments.values.contains(where:{$0.home==attachmentHome && $0.phase != .connected && RemoteDiagnostics.isCurrent($0,records:recoveryRecords)}) {
            try await reconnectCodexManagedLogin(home:attachmentHome,loginRequestID:loginRequestID)
            return
        }
        let grantReader=processReader
        let grantRecords=try await Task.detached(priority:.utility){try grantReader()}.value
        let roots=Set(ProcessDiscovery.sessions(grantRecords).filter{$0.agent == .codex}.map(\.id))
        var grants:[String:[ProcessRecord]]=[:]
        for process in grantRecords where roots.contains(process.key) {grants[process.key]=CodexSessionAttachment.toolHosts(process:process,records:grantRecords)}
        codexAttachmentToolHostGrants[attachmentHome]=grants
        defer {
            codexAttachmentToolHostGrants.removeValue(forKey:attachmentHome)
            revokeUnspentCodexToolHostGrants(home:attachmentHome)
        }
        // Only an explicit request may discard a Goal pause plan whose input
        // was proved absent. Rediscover its current thread/Goal from scratch.
        let unsent=codexSessionAttachments.values.filter{$0.home==attachmentHome && grants[$0.context.session.id] != nil && $0.canRetryUnsentGoalPause}.map{$0.context.session.id}
        if !unsent.isEmpty {
            var journal=codexSessionAttachments;for id in unsent {journal.removeValue(forKey:id)}
            try store.set("codexSessionAttachments",String(decoding:JSONEncoder().encode(journal),as:UTF8.self));codexSessionAttachments=journal
        }
        // A cancelled pre-exit Goal request can be resumed only after the same
        // Goal is independently observed paused. Never send its interrupt again.
        for var state in codexSessionAttachments.values.filter({$0.home==attachmentHome && $0.phase == .review && $0.exitNotStarted == true}) {
            guard let prior=state.goalBeforePause,let thread=state.context.conversationID,
                  grantRecords.contains(where:{$0.key==state.context.session.id}),
                  let paused=try CodexSessionAttachment.goalIfPresent(home:attachmentHome,threadID:thread),paused.status == .paused,
                  paused.instanceID==prior.instanceID,paused.createdAt==prior.createdAt,paused.objective==prior.objective,paused.tokenBudget==prior.tokenBudget else{continue}
            state.pausedGoal=paused;state.exitNotStarted=nil;state.context.deadline=Date().addingTimeInterval(120)
            state.phase = state.replacesTab && state.context.shell.tty==state.originalLogin?.tty ? .needsTab:.ready
            try saveCodexSessionAttachment(state)
        }
        // Only a user-triggered reconnect may retry a tab effect proved absent.
        // Unknown outcomes retain review and never create a second tab.
        for var state in codexSessionAttachments.values.filter({$0.home==attachmentHome && $0.phase == .review && $0.replacesTab && $0.preparationNotStarted == true}) {
            state.phase = .needsTab;state.preparationNotStarted=nil
            state.detail="사용자 요청으로 시작되지 않은 복구 탭 준비를 다시 확인합니다."
            try saveCodexSessionAttachment(state)
        }
        for var state in codexSessionAttachments.values.filter({$0.home==attachmentHome && [.ready,.needsTab].contains($0.phase)}) {
            state.authorizedToolHosts=grants[state.context.session.id] ?? []
            try saveCodexSessionAttachment(state)
        }
        let attachmentEpoch=codexAccountTransitionEpoch,attachmentReader=processReader
        let standalone=try await Task.detached(priority:.utility){
            try attachmentReader().contains {record in
                record.agent == .codex && record.tty != "??" && CodexServerLocation.executable(record) != nil && CodexServerLocation.connectedHome(pid:record.pid,hints:[attachmentHome])==nil
            }
        }.value
        if standalone || codexSessionAttachments.values.contains(where:{$0.home==attachmentHome && [.needsPause,.pauseReserved,.waitingPause,.needsTab,.tabReserved,.exitReserved,.waitingShell,.launchReserved,.verifying].contains($0.phase)}) {
            // A manual attempt can recover an earlier automatic setup failure.
            let status=try await codexManagedServerStatus(home:attachmentHome)
            let ready=status.canPrepare ? try await prepareCodexManagedServer(home:attachmentHome):status
            guard ready.phase == .running else{throw AppError.message(ready.detail)}
            codexAttachmentHomes.insert(attachmentHome)
            await ensureCodexManagedServers()
        }
        guard attachmentEpoch==codexAccountTransitionEpoch,!Task.isCancelled else{throw CancellationError()}
        let attachmentDeadline=Date().addingTimeInterval(125)
        while codexSessionAttachments.values.contains(where:{$0.home==attachmentHome && [.needsPause,.pauseReserved,.waitingPause,.needsTab,.tabReserved,.ready,.exitReserved,.waitingShell,.launchReserved,.verifying].contains($0.phase)}) {
            guard !Task.isCancelled,attachmentEpoch==codexAccountTransitionEpoch,!remoteInputStopped,!agentAccounts.codexLoginActive else{throw CancellationError()}
            guard Date()<attachmentDeadline else{throw AppError.message("기존 세션 연결 결과를 확인하고 있습니다. 같은 종료·실행 입력을 반복하지 않습니다.")}
            try await Task.sleep(for:.seconds(2));await ensureCodexManagedServers()
        }
        if let issue=codexSessionAttachments.values.first(where:{$0.home==attachmentHome && grants[$0.context.session.id] != nil && ($0.phase == .review || $0.goalBeforePause != nil && $0.stoppedThread==nil)}) {throw AppError.message("기존 세션 연결을 완료하지 못했습니다. "+issue.detail)}
        let remaining=try await Task.detached(priority:.utility){try attachmentReader()}.value
        for session in ProcessDiscovery.sessions(remaining) where grants[session.id] != nil && session.agent == .codex && CodexServerLocation.connectedHome(pid:session.pid,hints:[attachmentHome])==nil {
            if let selected=try? await CodexReplyTransport.selectedQueueTarget(session),selected.home==attachmentHome {throw AppError.message("기존 세션 연결이 남아 계정 전환을 보류했습니다. "+(codexSessionAttachmentNotice ?? "원래 작업과 Goal 상태를 확인해주세요."))}
        }
        try await reconnectCodexManagedLogin(home:attachmentHome,loginRequestID:loginRequestID)
    }
    private func reconnectCodexManagedLogin(home:String,loginRequestID:String?) async throws {
        if try await joinCodexAccountControl(home:home) {return}
        let epoch=codexAccountTransitionEpoch
        var ownsBusy=true
        codexAccountTransitionBusy=true
        defer {if ownsBusy,epoch==codexAccountTransitionEpoch {codexAccountTransitionBusy=false}}
        let home=try CodexAccountTransitionTarget.canonicalHome(home)
        let targets=try await codexLoginTargets()
        try Task.checkCancellation()
        guard epoch==codexAccountTransitionEpoch,!remoteInputStopped else {throw CancellationError()}
        guard codexAccountTransitionStates[home]?.held != true,!agentAccounts.codexLoginActive else {throw AppError.message(codexAccountControlBlockReason() ?? "현재 연결 상태를 확인해주세요.")}
        guard targets.contains(where:{$0.home==home}) else {
            if let issue=codexSessionAttachments.values.filter({$0.home==home && $0.phase == .review}).sorted(by:{$0.context.session.pid<$1.context.session.pid}).first {
                throw AppError.message("기존 세션 연결을 완료하지 못했습니다. "+issue.detail)
            }
            throw AppError.message("이 홈의 관리형 서버에 연결된 세션이 아직 없습니다. "+(codexSessionAttachmentNotice ?? "기존 대화의 연결 상태를 확인해주세요."))
        }
        try persistCodexAccountTransitionEnabled(true)
        let requestID=loginRequestID ?? UUID().uuidString
        try recordCodexLoginRefresh(home:home,id:requestID)
        if loginRequestID != nil {lastRecordedNativeCodexLoginID = requestID}
        for var state in codexSessionAttachments.values.filter({$0.home==home && $0.phase == .connected && $0.stoppedThread != nil && $0.continuationLoginRequestID==nil}) {state.continuationLoginRequestID=requestID;try saveCodexSessionAttachment(state)}
        var failures=codexNativeAttachmentFailures;failures.remove(home)
        try store.set("codexNativeAttachmentFailures.v1",String(decoding:JSONEncoder().encode(Array(failures).sorted()),as:UTF8.self));codexNativeAttachmentFailures=failures
        if let loginRequestID, codexNativeAttachmentPending[home] == loginRequestID { codexNativeAttachmentPending.removeValue(forKey: home) }
        codexAccountTransitionBusy=false;ownsBusy=false
        if codexAccountCheckTask != nil {codexAccountNativeWakePending=true}
        await checkCodexAccountTransitions()
        codexAccountTransitionSignal.notify()
    }
    private func performCodexAccountTransitionCheck(epoch:UUID) async {
        guard epoch==codexAccountTransitionEpoch else{return}
        guard !remoteInputStopped, !codexAccountTransitionBusy,
              codexAccountTransitionEnabled || codexAccountTransitionHeld else { return }
        codexAccountTransitionBusy = true; defer {if epoch==codexAccountTransitionEpoch {codexAccountTransitionBusy = false}}
        do {
            let reader = codexAccountProcessReader
            let records = try await Task.detached(priority: .utility) { try reader() }.value
            let targets = try await codexAccountTargetReader(records)
            guard !Task.isCancelled, epoch == codexAccountTransitionEpoch else { return }
            guard Set(targets.map(\.home)).count == targets.count else { throw AppError.message("같은 Codex 홈의 연결이 중복되어 전환을 보류했습니다.") }
            try updateCodexAccountMembership(targets)
            let visible = ProcessDiscovery.sessions(records).filter { $0.agent == .codex && $0.phase != .ended }.count
            let covered = targets.reduce(0) { $0 + $1.witnesses.count }
            let homes=Set(targets.map(\.home))
            let journal=codexAccountTransitionStates.filter {home,state in
                guard state.phase != .ready else { return false }
                return homes.contains(home) || state.phase != .unsupported || state.restartReserved || !state.reservations.isEmpty || !(state.resumeReservations ?? [:]).isEmpty || !state.threads.isEmpty || !state.witnesses.isEmpty
            }
            if journal.count != codexAccountTransitionStates.count {
                try store.set(Self.codexAccountJournalKey,String(decoding:JSONEncoder().encode(journal),as:UTF8.self))
                codexAccountTransitionStates=journal
            }
            codexAccountCoordinators = codexAccountCoordinators.filter { homes.contains($0.key) || journal[$0.key] != nil }
            var notice = targets.isEmpty ? "관리형 Codex 서버 연결을 아직 확인하지 못했습니다. 실행 중인 Codex를 유지하고 연결을 다시 확인해주세요."
                : visible > covered ? "Codex \(visible - covered)개는 관리형 서버 연결을 확인하지 못해 자동 전환에서 제외했습니다." : nil
            // A finished or stopped record keeps its own summary, so the
            // reason its latest check failed is listed beside it. A reason
            // stays until that home is read again, which keeps the line from
            // disappearing while a check is running.
            func publishNotice() {
                let reasons = targets.map(\.home).sorted().compactMap { home -> String? in
                    guard let coordinator = codexAccountCoordinators[home], let issue = coordinator.issue else { return nil }
                    let pending = codexAccountLoginRequests[home].map { $0 != coordinator.state.loginRequestID } == true
                    return (targets.count > 1 ? (home as NSString).abbreviatingWithTildeInPath + ": " : "")
                        + (pending ? "새 로그인을 아직 적용하지 못했습니다. " : "로그인 변경 여부를 확인하지 못했습니다. ") + issue
                }
                let lines = [notice].compactMap { $0 } + reasons
                codexAccountTransitionNotice = lines.isEmpty ? nil : lines.joined(separator: "\n")
            }
            publishNotice()
            func priority(_ target: CodexAccountTransitionTarget) -> Int {
                let state = codexAccountTransitionStates[target.home]
                if let receipt = codexAccountLoginRequests[target.home], receipt != state?.loginRequestID { return 0 }
                if recentlyChangedCodexHomes.contains(target.home) { return 1 }
                return state?.held == true ? 2 : 3
            }
            for target in targets.sorted(by: { (priority($0), $0.home) < (priority($1), $1.home) }) {
                if codexNativeAttachmentPending[target.home] != nil || codexSessionAttachments.values.contains(where: {
                    $0.home == target.home && [.needsPause,.pauseReserved,.waitingPause,.needsTab,.tabReserved,.exitReserved,.waitingShell,.launchReserved,.verifying].contains($0.phase)
                }) { continue }
                if codexNativeAttachmentFailures.contains(target.home) || codexSessionAttachments.values.contains(where:{plan in plan.home==target.home && plan.goalBeforePause != nil && (plan.phase == .review && records.contains(where:{$0.key==plan.context.session.id}) || plan.phase == .connected && plan.stoppedThread==nil)}) {notice="기존 Goal의 서버 연결을 먼저 확인해주세요. 계정 전환은 보류했습니다.";publishNotice();continue}
                guard !Task.isCancelled, epoch == codexAccountTransitionEpoch else { return }
                let prior = codexAccountTransitionStates[target.home]
                let latest = codexAccountLoginRequests[target.home]
                let replacing = prior?.waitingBeforeRestart == true && latest != nil && latest != prior?.loginRequestID
                if codexAccountCoordinators[target.home] == nil || (codexAccountCoordinators[target.home]?.target != target && (prior?.held != true || prior?.canRefreshPreparation == true || replacing)) {
                    let home = target.home
                    let coordinator = CodexAccountTransitionCoordinator(target: target, state: codexAccountTransitionStates[home],
                        services: codexAccountTransitionServices, save: { [weak self] state in
                            guard let self, epoch == self.codexAccountTransitionEpoch else { throw CancellationError() }
                            var journal = self.codexAccountTransitionStates; journal[home] = state.phase == .ready ? nil : state
                            try self.store.set(Self.codexAccountJournalKey, String(decoding: JSONEncoder().encode(journal), as: UTF8.self))
                        }, changed: { [weak self] state in
                            guard let self, epoch == self.codexAccountTransitionEpoch else { return }
                            let previous=self.codexAccountTransitionStates[home]
                            if state.phase == .ready, previous == nil { return }
                            self.codexAccountTransitionStates[home] = state.phase == .ready ? nil : state
                            if previous?.phase != state.phase {self.invalidateCodexAccountInspection(home:home)}
                            if previous?.held != true, state.held {
                                self.holdCodexAccountInputs(home:home)
                                self.startCodexAccountMembershipRefresh()
                            }
                        })
                    codexAccountCoordinators[home] = coordinator
                    if coordinator.state.phase != .ready { codexAccountTransitionStates[home] = coordinator.state }
                }
                // A cancelled task cannot retract bytes already dispatched.
                // Drain all owned input transports before interrupting a turn.
                if codexAccountTransitionStates[target.home]?.held == true, !codexAccountInputsDrained(home:target.home) { continue }
                let native=agentAccounts.nativeCodexLogin
                let nativeHome=native?.resolvedHome ?? native.flatMap{try? CodexAccountTransitionTarget.canonicalHome($0.home)}
                if nativeHome==target.home,native?.active==true {continue}
                // Bind each successful job once, even before its queued
                // completion callback. A later manual reconnect must retain
                // its newer receipt rather than inherit the old job again.
                if nativeHome==target.home,native?.phase=="succeeded",let id=native?.id {
                    try recordNativeCodexLoginRefresh(home:target.home,id:id)
                }
                let stopped=codexSessionAttachments.values.filter{$0.home==target.home && $0.phase == .connected && $0.continuationLoginRequestID != nil && $0.continuationLoginRequestID==codexAccountLoginRequests[target.home]}.compactMap(\.stoppedThread)
                let reason=codexAccountCoordinators[target.home]?.issue
                await codexAccountCoordinators[target.home]?.check(loginRequestID:codexAccountLoginRequests[target.home],preStoppedGoals:stopped, inputsDrained:{ self.codexAccountInputsDrained(home:target.home) })
                guard epoch == codexAccountTransitionEpoch else { return }
                // Another flow may have published its own result meanwhile.
                if codexAccountCoordinators[target.home]?.issue != reason { publishNotice() }
            }
            for home in codexAccountTransitionStates.keys where codexAccountTransitionStates[home]?.held == true && !targets.contains(where: { $0.home == home }) {
                let detail = "원래 Codex 서버·창을 찾지 못했습니다. 자동 명령을 반복하지 않고 대기합니다."
                if let coordinator = codexAccountCoordinators[home] { try coordinator.targetUnavailable() }
                else {
                    var state = codexAccountTransitionStates[home]!
                    state.phase = .review; state.detail = detail
                    var journal = codexAccountTransitionStates; journal[home] = state
                    try store.set(Self.codexAccountJournalKey, String(decoding: JSONEncoder().encode(journal), as: UTF8.self))
                    codexAccountTransitionStates = journal
                }
            }
        } catch {
            guard epoch == codexAccountTransitionEpoch else { return }
            codexAccountObservedTargets=[];codexAccountMembershipVerifiedAt=nil
            codexAccountTransitionNotice = error.localizedDescription
        }
    }
    public func cancelCodexAccountTransition(home: String) throws {
        guard !codexAccountTransitionBusy else { throw AppError.message("현재 계정 확인·전환 결과를 기다려주세요.") }
        if let coordinator = codexAccountCoordinators[home] { try coordinator.cancel(); return }
        guard var state = codexAccountTransitionStates[home], state.canCancel else { return }
        state.phase = .cancelled; state.detail = "나머지 자동 전환을 중지했습니다. 이미 중단한 작업은 대기 상태로 유지합니다."
        var journal = codexAccountTransitionStates; journal[home] = state
        try store.set(Self.codexAccountJournalKey, String(decoding: JSONEncoder().encode(journal), as: UTF8.self))
        codexAccountTransitionStates = journal
    }
    private func codexAccountInputsDrained(home:String)->Bool {
        sessions.values.filter { $0.agent == .codex && codexAccountTransitionInputHeld($0,home:home) }.allSatisfy { session in
            !automaticInputBusy(session.id) && !remoteInputSessions.contains(session.id) && !sendingMessages.contains(session.id) &&
                !changingGoals.contains(session.id) && !session.questions.contains { replyingQuestions.contains($0.id) }
        }
    }
    private func holdCodexAccountInputs(home:String) {
        // Each affected session has its own cancellation epoch and dispatch
        // barrier. A global revision also cancels unrelated queued approvals.
        for id in sessions.keys where sessions[id].map({$0.agent == .codex && codexAccountTransitionInputHeld($0,home:home)}) == true {
            automationRuntime.reset(id)
            screens[id]?.scheduledID = nil
            cancelCodexProgressCheck(id); codexProgressTrackers.removeValue(forKey: id)
            cancelTerminalChoice(id); cancelCapacityResume(id)
            for question in sessions[id]?.questions ?? [] { cancelAutomaticQuestionReply(question.id) }
        }
        publish()
    }
    func startCodexManagedServerPolling() {
        guard codexManagedServerAutomaticTask==nil else{return}
        codexManagedServerAutomaticTask=Task { [weak self] in
            while !Task.isCancelled {
                await self?.ensureCodexManagedServers()
                do {try await Task.sleep(for:.seconds(self?.codexSessionAttachments.values.contains(where:{![.connected,.review].contains($0.phase)}) == true ? 2:30))} catch {break}
            }
        }
    }
    func startCodexAccountTransitionPolling() {
        guard codexAccountTransitionTask == nil else { return }
        let observation=codexAccountTransitionSignal.observe()
        codexAccountTransitionTask = Task { [weak self] in
            await observation.waitForChange(timeout:0)
            while !Task.isCancelled, let self {
                let revision = self.codexAccountTransitionSignal.revision
                let phases = self.codexAccountTransitionStates.mapValues(\.phase)
                await self.checkCodexAccountTransitions()
                if self.codexAccountTransitionSignal.revision != revision { continue }
                if self.codexAccountTransitionHeld || !self.codexAccountTransitionEnabled {
                    // A completed step can be verified immediately. Still take the
                    // full discovery and input-drain barriers on the next pass.
                    // Unchanged waits and review holds must not spin.
                    let pending = self.codexAccountTransitionStates.filter { $0.value.held && $0.value.phase != .review }
                    if pending.contains(where: { phases[$0.key] != $0.value.phase }) { continue }
                    await observation.waitForChange(timeout: pending.isEmpty ? 30 : 2)
                    continue
                }
                // Only compare credential-file metadata between full checks. A native login
                // wakes the same observer directly. Keychain-only changes use the full check.
                let homes = self.codexAccountObservedTargets.map(\.home)
                let baseline = homes.map(CodexAccountIdleProbe.credentialStamp)
                let clock = ProcessInfo.processInfo
                let deadline = clock.systemUptime + 30
                self.recentlyChangedCodexHomes.removeAll()
                repeat {
                    await observation.waitForChange(timeout: min(2, max(0, deadline - clock.systemUptime)))
                    if Task.isCancelled || self.codexAccountTransitionSignal.revision != revision || !self.codexAccountTransitionEnabled { break }
                    self.recentlyChangedCodexHomes = Set(homes.indices.compactMap { index in
                        CodexAccountIdleProbe.credentialStamp(homes[index]) == baseline[index] ? nil : homes[index]
                    })
                } while self.recentlyChangedCodexHomes.isEmpty && clock.systemUptime < deadline
            }
        }
    }
    func codexProgressToken(_ id:String,at date:Date)->String? {
        guard let value=codexProgressHistory[id],date.timeIntervalSince(value.at)>=(-5),date.timeIntervalSince(value.at)<20 else {return nil}
        let turn=codexTurns[id]?.state
        return value.token+":"+(turn?.turnID ?? "")+":"+(turn?.status ?? "")
    }
    private func codexProgressFinishedTurn(_ id:String)->String? {
        guard let turn=codexTurns[id],abs(Date().timeIntervalSince(turn.observedAt))<20,
              let status=turn.state.status,["completed","failed","interrupted"].contains(status) else {return nil}
        return status
    }
    func codexProgressEligible(_ session:AgentSession,allowInterrupted:Bool=false)->Bool {
        !hasManualGoalHold(session.id) && !hasOSPermissionWait(session.id) && !remoteInputStopped && snapshot.codexProgressRecoveryEnabled != false && !snapshot.paused && session.automatic &&
            session.agent == .codex && session.terminal == .terminal && session.channel == .terminalScreen && session.phase != .ended &&
            (codexProgressFinishedTurn(session.id)==nil || allowInterrupted && codexProgressFinishedTurn(session.id)=="interrupted")
    }
    func observeCodexProgress(_ id:String,raw:String,generation:String,at now:Date) {
        guard let session=sessions[id] else {codexProgressTrackers.removeValue(forKey:id);return}
        if codexProgressJobs[id] != nil {return}
        if session.agent == .codex,session.terminal == .terminal,session.phase == .working,let finished=codexProgressFinishedTurn(id) {
            codexProgressTrackers.removeValue(forKey:id)
            let label=finished=="completed" ? "완료":finished=="failed" ? "실패":"중단"
            sessions[id]?.codexProgressRecovery = .init(phase:.review,lastProgressAt:session.codexProgressRecovery?.lastProgressAt ?? codexTurns[id]!.observedAt,detail:"대화 기록에서는 현재 차례가 \(label) 상태입니다. 화면의 Working 표시만으로 자동 중단하거나 다시 실행하지 않습니다.",historyAvailable:true)
            return
        }
        guard codexProgressEligible(session),session.phase == .working,
              !session.pendingInTerminal,session.unansweredQuestions.allSatisfy({$0.hasLaterUserMessage == true}),
              let fingerprint=CodexProgressScreen.workingFingerprint(raw) else {
            codexProgressTrackers.removeValue(forKey:id)
            if session.codexProgressRecovery?.phase != .review {sessions[id]?.codexProgressRecovery=nil}
            return
        }
        let token=codexProgressToken(id,at:now)
        var tracker:CodexProgressTracker
        if let current=codexProgressTrackers[id] {tracker=current;tracker.observe(fingerprint:fingerprint,generation:generation,at:now,historyToken:token)}
        else {
            let previous=store.value("codexProgressRecovery:"+id).flatMap {try? JSONDecoder().decode(CodexProgressRecovery.self,from:Data($0.utf8))}
            tracker = .init(fingerprint:fingerprint,generation:generation,at:now,historyToken:token,previous:previous)
        }
        if tracker.status.checks>=3,now.timeIntervalSince(tracker.status.lastProgressAt)>=codexProgressTimeout {
            tracker.set(.review,detail:"자동 진행 확인을 3회 시도했습니다. 원래 Codex의 진행 상황을 직접 확인해주세요.")
        }
        codexProgressTrackers[id]=tracker;sessions[id]?.codexProgressRecovery=tracker.status
        if tracker.isDue(at:now,timeout:codexProgressTimeout),!userInputHasPriority(id) {try? requestCodexProgressCheck(id)}
    }
}
