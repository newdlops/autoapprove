import SwiftUI
import AppKit
import AutoApproveCore

@MainActor struct CodexLoginSettings: View {
    @Environment(\.automationWindowVisible) private var windowVisible
    let accounts: AgentAccounts
    let targets: () async throws -> [CodexAccountTransitionTarget]
    let transitionEnabled: Bool
    let transitionBusy: Bool
    let completed: () async -> Void
    var startLogin: ((CodexAccountTransitionTarget) async throws -> Void)? = nil
    var preferredHome:String? = nil
    var reconnect:((String) async throws -> Void)? = nil
    var setupHomes:(() async throws->[String])? = nil
    var serverStatus:((String) async throws->CodexManagedServerStatus)? = nil
    var prepareServer:((String) async throws->CodexManagedServerStatus)? = nil
    var inspectAccount:((String) async throws->CodexAccountInspection)? = nil
    var speedEngine: ApprovalEngine? = nil
    var homeNames:[String:String]=[:]
    var requestedHome:String?=nil
    var groupFocusRequest:String?=nil
    var onLoginActivityChanged:((Bool)->Void)?=nil
    var transitionStates:[String:CodexAccountTransitionState]=[:]
    private struct Transition:Equatable {
        let home:String
        let phase:CodexAccountTransitionState.Phase?
        let request:String?
        let account:String?
        var switching:Bool { phase == .restarting || phase == .reconnecting }
    }
    private var transition:Transition {
        let state=transitionStates[selected]
        return Transition(home:selected,phase:state?.phase,request:state?.loginRequestID,account:state?.account)
    }
    private struct GroupInputs:Equatable {let names:[String:String];let home:String?}
    @State private var handledGroupHome:String?
    @State private var homes:[CodexAccountTransitionTarget]=[]
    @State private var liveHomes:Set<String>=[]
    @State private var selected=NSHomeDirectory()+"/.codex"
    @State private var loading=true
    @State private var startingLogin=false
    @State private var job:NativeCodexLoginState?
    @State private var error:String?
    @State private var otherLogin=false
    @State private var managedServer:CodexManagedServerStatus?
    @State private var preparingServer=false
    @State private var reconnecting=false
    @State private var visible=true
    @State private var targetsRequest=UUID()
    @State private var serverRequest=UUID()
    @State private var serverHome:String?
    @State private var serverTask:Task<Void,Never>?
    @State private var checkingServer=false
    @State private var serverObservedAt:Date?
    @State private var inspection:CodexAccountInspection?
    @State private var previewIdentity:CodexServerAccountIdentity?
    @State private var inspectionError:String?
    @State private var inspectionStale=false
    @State private var inspectionRequest=UUID()
    @State private var inspectionHome:String?
    @State private var inspectionTask:Task<Void,Never>?
    @State private var checkingAccount=false
    @State private var canonicalSelection: String?
    @State private var canonicalPreference: String?
    private var scopedJob:NativeCodexLoginState? {
        let current=accounts.nativeCodexLogin
        let home=current?.resolvedHome ?? current.flatMap{try? CodexAccountTransitionTarget.canonicalHome($0.home)}
        let preferred=canonicalPreference
        return preferredHome==nil || home==preferred ? current:nil
    }
    private func belongsToSelection(_ job:NativeCodexLoginState?)->Bool {
        guard let job,let home=job.resolvedHome ?? (try? CodexAccountTransitionTarget.canonicalHome(job.home)) else{return false}
        return home==canonicalSelection
    }
    private var currentInspection:CodexAccountInspection? {
        guard inspectionHome==selected,inspection?.home==selected else{return nil}
        return inspection
    }
    private var sessionCount:Int? {
        if !inspectionStale,let currentInspection{return currentInspection.connectedSessions}
        return homes.first(where:{$0.home==selected})?.witnesses.count
    }
    var body:some View {
        CodexLoginContent(homes:homes.map(\.home),selected:$selected,loading:loading,
            job:belongsToSelection(job) ? job:nil,disabled:transitionBusy || otherLogin || preparingServer || reconnecting || startingLogin,
            loginDisabled: otherLogin || preparingServer || reconnecting || startingLogin || (startLogin == nil && transitionBusy),
            error:error,transitionEnabled:transitionEnabled,begin:{
                guard !startingLogin else{return}
                let home=selected
                invalidateInspection(keepingValue:true);startingLogin=true
                Task {
                    defer{startingLogin=false}
                    do {
                        let target: CodexAccountTransitionTarget
                        if preferredHome != nil {
                            let live = try await targets()
                            guard let scoped = live.first(where: { $0.home == home }) else {
                                throw AppError.message("선택한 세션의 연결이 바뀌었습니다. 계정을 새로 확인해주세요.")
                            }
                            target = scoped
                        } else {
                            target = homes.first(where: { $0.home == home }) ?? .init(home: home, executable: "codex")
                        }
                        try Task.checkCancellation()
                        if let startLogin { try await startLogin(target) }
                        else { try accounts.beginNativeCodexLogin(target) }
                        job=accounts.nativeCodexLogin;error=nil
                    }catch{self.error=error.localizedDescription;requestAccountInspection(force:true)}
                }
            },cancel:{
                invalidateInspection(keepingValue:true)
                accounts.cancelNativeCodexLogin();job=accounts.nativeCodexLogin
                requestAccountInspection(force:true)
            },open:{value in
                guard AgentAccountOutput.validURL(value,agent:"codex-browser"),let url=URL(string:value),NSWorkspace.shared.open(url) else{
                    error="로그인 페이지를 열지 못했습니다. 브라우저 연결을 확인하고 다시 시도해주세요.";return
                }
            },reconnect:reconnect.map{action in {
                guard !reconnecting else{return}
                let home=selected;reconnecting=true;invalidateInspection(keepingValue:true)
                Task {
                    defer{reconnecting=false}
                    do{try await action(home);error=nil;await reloadTargets()}
                    catch{let message=error.localizedDescription;await reloadTargets();self.error=message}
                }
            }},canReconnect:(sessionCount ?? 0)>0 || (serverHome==selected && managedServer?.phase == .running),
            connectedCount:sessionCount,
            refreshTargets:{Task{await reloadTargets()}},serverStatus:managedServer,preparingServer:preparingServer,
            prepareServer:prepareServer.map{action in {
                let home=selected;preparingServer=true
                Task {
                    defer{preparingServer=false}
                    do{
                        let result=try await action(home);await reloadTargets()
                        if selected==home,result.phase == .unavailable,managedServer?.phase != .running{managedServer=result}
                    }catch{self.error=error.localizedDescription;requestServerStatus(force:true)}
                }
            }},checkingServer:checkingServer,serverObservedAt:serverObservedAt,
            inspection:currentInspection,inspectionError:inspectionHome==selected ? inspectionError:nil,checkingAccount:checkingAccount,inspectionStale:inspectionStale,
            inspectAccount:inspectAccount.map{_ in {requestAccountInspection(force:true)}},speedEngine:speedEngine,homeNames:homeNames,focusRequest:groupFocusRequest,
            startingLogin:startingLogin,reconnecting:reconnecting,previewIdentity:inspectionHome==selected ? previewIdentity:nil)
        .onChange(of:GroupInputs(names:homeNames,home:requestedHome)){_,input in
            guard preferredHome==nil else{return}
            if input.home==nil || handledGroupHome==input.home {
                guard !loading,!Set(input.names.keys).isSubset(of:Set(homes.map(\.home))) else{return}
            }
            Task {
                await reloadTargets()
                guard visible,GroupInputs(names:homeNames,home:requestedHome)==input,let home=input.home,handledGroupHome != home,
                      let canonical=try? CodexAccountTransitionTarget.canonicalHome(home),homes.contains(where:{$0.home==canonical}) else{return}
                handledGroupHome=home
                selected=canonical
            }
        }
        .onChange(of:selected){_,newHome in
            canonicalSelection = try? CodexAccountTransitionTarget.canonicalHome(newHome)
            otherLogin=accounts.codexLoginActive && (job?.active != true || !belongsToSelection(job))
            if serverHome != selected{
                serverRequest=UUID();serverTask?.cancel();serverTask=nil;checkingServer=false;managedServer=nil;serverObservedAt=nil;serverHome=nil
            }
            if inspectionHome != selected{invalidateInspection(keepingValue:false)}
            if !loading{requestServerStatus();requestAccountInspection()}
        }
        .onChange(of:transition){old,next in
            // Background checks take the same busy lock as a real switch.
            // Only the selected home's transition can invalidate this view.
            guard old.home==next.home else{return}
            if next.switching {invalidateInspection(keepingValue:true)}
            else if !reconnecting {requestAccountInspection(force:true)}
        }
        .task(id:windowVisible ? transition:nil) {
            guard windowVisible,inspectAccount != nil,!transition.switching else{return}
            let home=selected
            var revision=CodexAccountInspection.loginRevision(home:home)
            var nextCheck=ProcessInfo.processInfo.systemUptime+30
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(2))} catch {return}
                guard selected==home,visible else{return}
                let current=CodexAccountInspection.loginRevision(home:home)
                let now=ProcessInfo.processInfo.systemUptime
                if revision != current || now>=nextCheck {
                    guard !loading,!startingLogin,!reconnecting,!checkingAccount,job?.active != true else{continue}
                    revision=current;nextCheck=now+30
                    requestAccountInspection(force:true)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)){_ in
            refreshIfNeeded()
        }
        .onDisappear{
            visible=false;targetsRequest=UUID();serverRequest=UUID();serverTask?.cancel();serverTask=nil
            invalidateInspection(keepingValue:true)
        }
        .task(id: windowVisible ? (preferredHome ?? "") : nil) {
            guard windowVisible else {visible=false;invalidateInspection(keepingValue:true);return}
            visible=true
            canonicalSelection = try? CodexAccountTransitionTarget.canonicalHome(selected)
            canonicalPreference = preferredHome.flatMap { try? CodexAccountTransitionTarget.canonicalHome($0) }
            let waitForLogin = accounts.observeCodexLogin()
            if job == nil { job = scopedJob }
            var reportedBusy=accounts.codexLoginActive
            onLoginActivityChanged?(reportedBusy)
            await reloadTargets(preferJob:true)
            while !Task.isCancelled {
                let busy=accounts.codexLoginActive
                if busy != reportedBusy{reportedBusy=busy;onLoginActivityChanged?(busy)}
                let next=scopedJob
                otherLogin=busy && (next?.active != true || !belongsToSelection(next))
                let succeeded=next?.phase=="succeeded" && (job?.phase != "succeeded" || next?.id != job?.id)
                let changed=next?.id != job?.id || next?.phase != job?.phase
                let relevant=belongsToSelection(next) || belongsToSelection(job)
                job=next
                if changed,relevant {
                    invalidateInspection(keepingValue:true)
                    if next?.active != true,!succeeded{requestAccountInspection(force:true)}
                }
                if succeeded,relevant{error=nil;await completed();await reloadTargets()}
                await waitForLogin()
            }
        }
    }
    private func refreshIfNeeded() {
        guard visible,!loading,!startingLogin,!reconnecting,!checkingAccount,!transition.switching,
              job?.active != true,Date().timeIntervalSince(currentInspection?.observedAt ?? .distantPast)>2 else{return}
        requestAccountInspection(force:true)
    }
    private func candidates() async -> [String] {
        guard let setupHomes else{return []}
        return (try? await setupHomes()) ?? []
    }
    private func reloadTargets(preferJob:Bool=false) async {
        guard visible,!Task.isCancelled else{return}
        let request=UUID();targetsRequest=request;loading=true
        defer{
            if targetsRequest==request{
                loading=false
                if visible,!Task.isCancelled{requestServerStatus(force:true);requestAccountInspection(force:true)}
            }
        }
        do{
            // Keep a session/group-scoped view on its requested home even when
            // live target discovery fails. Never fall back to the default login.
            if let preferredHome{selected=try CodexAccountTransitionTarget.canonicalHome(preferredHome)}
            async let setup=candidates()
            var found=try await targets();try Task.checkCancellation()
            guard targetsRequest==request,visible else{return}
            liveHomes=Set(found.map(\.home))
            let candidates=await setup
            try Task.checkCancellation();guard targetsRequest==request,visible else{return}
            for home in candidates where !found.contains(where:{$0.home==home}){found.append(.init(home:home,executable:"codex"))}
            let defaultHome=try CodexAccountTransitionTarget.canonicalHome(NSHomeDirectory()+"/.codex")
            if preferredHome==nil,!found.contains(where:{$0.home==defaultHome}){found.insert(.init(home:defaultHome,executable:"codex"),at:0)}
            homes=found
            if let preferredHome{selected=try CodexAccountTransitionTarget.canonicalHome(preferredHome)}
            else if preferJob,let job,job.active,let home=job.resolvedHome ?? (try? CodexAccountTransitionTarget.canonicalHome(job.home)),found.contains(where:{$0.home==home}){selected=home}
            else if preferJob,!liveHomes.contains(selected),let live=found.first(where:{liveHomes.contains($0.home)}){selected=live.home}
            else if preferJob,liveHomes.isEmpty,let candidate=candidates.first{selected=candidate}
            else if !found.contains(where:{$0.home==selected}){selected=found.first?.home ?? defaultHome}
            error=nil
        }catch is CancellationError{}catch{
            guard targetsRequest==request,visible else{return}
            liveHomes=[];homes=[]
            self.error=preferredHome==nil ? "실행 중인 Codex 연결을 확인하지 못했습니다. 연결을 다시 확인하거나 선택한 홈으로 로그인할 수 있습니다.":"선택한 세션의 연결을 확인하지 못했습니다. 연결을 다시 확인해주세요."
        }
    }
    private func requestServerStatus(force:Bool=false) {
        guard visible,let serverStatus else{return}
        let home=selected
        if checkingServer,serverHome==home{return}
        if !force,serverHome==home,managedServer != nil{return}
        if serverHome != home{managedServer=nil;serverObservedAt=nil}
        serverTask?.cancel();serverHome=home;checkingServer=true
        let request=UUID();serverRequest=request
        serverTask=Task {
            defer{if serverRequest==request{checkingServer=false;serverTask=nil}}
            do{
                let value=try await serverStatus(home);try Task.checkCancellation()
                guard visible,selected==home,serverRequest==request else{return}
                managedServer=value;serverObservedAt=Date()
            }catch is CancellationError{}catch{
                guard visible,selected==home,serverRequest==request else{return}
                managedServer = .init(phase:.unavailable,detail:"관리형 서버 상태를 읽지 못했습니다. 로그인과 계정 확인은 별도로 사용할 수 있습니다.")
            }
        }
    }
    private func invalidateInspection(keepingValue:Bool) {
        inspectionRequest=UUID();inspectionTask?.cancel();inspectionTask=nil;checkingAccount=false;inspectionError=nil
        previewIdentity=nil
        inspectionStale=keepingValue && inspection != nil
        if !keepingValue{inspection=nil;inspectionHome=nil}
    }
    private func requestAccountInspection(force:Bool=false) {
        guard visible,let inspectAccount,!transition.switching else{return}
        let home=selected
        if checkingAccount,inspectionHome==home{return}
        if !force,inspectionHome==home,inspection != nil{return}
        if inspectionHome != home{inspection=nil;inspectionError=nil}
        inspectionTask?.cancel();inspectionHome=home;checkingAccount=true;inspectionStale=inspection != nil;inspectionError=nil;previewIdentity=nil
        let request=UUID();inspectionRequest=request
        let target=homes.first{$0.home==home && !$0.witnesses.isEmpty}
        inspectionTask=Task {
            let preview=Task { @MainActor in
                guard let target,inspection==nil,job?.active != true else{return}
                do {
                    try await Task.sleep(for:.milliseconds(150))
                    guard inspectionRequest==request,visible,selected==home else{return}
                    let identity=try await CodexServerAccountIdentity.connectedPreview(target)
                    guard !Task.isCancelled,inspectionRequest==request,visible,selected==home else{return}
                    previewIdentity=identity
                } catch { /* The complete comparison owns error reporting. */ }
            }
            defer{
                preview.cancel()
                if inspectionRequest==request{checkingAccount=false;inspectionTask=nil;previewIdentity=nil}
            }
            do{
                let value=try await inspectAccount(home);try Task.checkCancellation()
                guard visible,selected==home,inspectionRequest==request else{return}
                guard value.home==home else{throw AppError.message("로그인 그룹이 바뀌었습니다. 다시 확인해주세요.")}
                if value.identity==nil,value.savedIdentity==nil,inspection != nil {
                    inspectionError=value.detail;inspectionStale=true
                } else {
                    inspection=value;inspectionStale=belongsToSelection(scopedJob) && scopedJob?.active==true
                }
            }catch is CancellationError{}catch{
                guard visible,selected==home,inspectionRequest==request else{return}
                inspectionError=error.localizedDescription;inspectionStale=inspection != nil
            }
        }
    }
}

struct CodexLoginContent: View {
    let homes: [String]
    @Binding var selected: String
    let loading: Bool
    let job: NativeCodexLoginState?
    let disabled: Bool
    var loginDisabled: Bool? = nil
    let error: String?
    let transitionEnabled: Bool
    let begin: () -> Void
    let cancel: () -> Void
    let open: (String) -> Void
    var reconnect:(()->Void)? = nil
    var canReconnect=true
    var connectedCount:Int? = nil
    var refreshTargets:(()->Void)? = nil
    var serverStatus:CodexManagedServerStatus? = nil
    var preparingServer=false
    var prepareServer:(()->Void)? = nil
    var checkingServer=false
    var serverObservedAt:Date? = nil
    var inspection:CodexAccountInspection? = nil
    var inspectionError:String? = nil
    var checkingAccount=false
    var inspectionStale=false
    var inspectAccount:(()->Void)? = nil
    var speedEngine: ApprovalEngine? = nil
    var homeNames:[String:String]=[:]
    var focusRequest:String?=nil
    var startingLogin=false
    var reconnecting=false
    var previewIdentity:CodexServerAccountIdentity?=nil
    @FocusState private var groupFocused:Bool
    private var active: Bool { job?.active == true }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if homeNames.isEmpty{Text("Codex 로그인").font(.callout.weight(.semibold)).foregroundStyle(.primary)}
            if homes.count > 1 {
                Picker(homeNames.isEmpty ? "로그인할 Codex 홈":"로그인 그룹", selection: $selected) {
                    ForEach(homes, id: \.self) { Text(homeNames[$0] ?? $0).lineLimit(1).truncationMode(.middle).help($0).tag($0) }
                }.disabled(active || loading || preparingServer || startingLogin || reconnecting).focused($groupFocused)
                    .onChange(of:focusRequest){_,home in
                        if let home,selected==(try? CodexAccountTransitionTarget.canonicalHome(home)){groupFocused=true}
                    }
                    .onChange(of:selected){_,home in
                        if let focusRequest,home==(try? CodexAccountTransitionTarget.canonicalHome(focusRequest)){groupFocused=true}
                    }
            }
            if homes.count==1,let name=homeNames[selected]{Text(name).font(.callout.weight(.semibold))}
            Text(active ? job?.home ?? selected : selected)
                .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            accountSummary
            ViewThatFits(in:.horizontal) {
                HStack(spacing:8){loginButtons;connectionButtons}
                VStack(alignment:.leading,spacing:8){loginButtons;connectionButtons}
            }
            if startingLogin || reconnecting {
                HStack(spacing:6) {
                    ProgressView().controlSize(.small)
                    Text(startingLogin ? "브라우저 로그인 준비 중…":"저장된 로그인으로 재연결 중…")
                }.accessibilityElement(children:.combine)
            }
            if let job,job.phase != "succeeded" || checkingAccount || inspection?.savedIdentity?.authenticated==true {
                HStack(spacing: 6) {
                    if ["starting", "verifying"].contains(job.phase) { ProgressView().controlSize(.small) }
                    if job.phase=="succeeded" {Image(systemName:"checkmark.circle.fill").foregroundStyle(.green)}
                    Text(title(job)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
                if job.phase == "waiting", let url = job.url, AgentAccountOutput.validURL(url, agent: "codex-browser") {
                    Button("로그인 페이지 다시 열기") { open(url) }
                    Text("auth.openai.com").font(.caption)
                    Text("열린 브라우저에서 로그인한 뒤 이 창에서 완료를 기다려주세요.").font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error {
                Label {Text(error).foregroundStyle(.primary)} icon: {Image(systemName:"exclamationmark.circle").foregroundStyle(.red)}
                    .fixedSize(horizontal:false,vertical:true)
            }
            if reconnect != nil {
                if !loading,!canReconnect,!checkingServer {
                    Label("이 그룹의 서버 연결을 확인하지 못했습니다. 로그인은 바로 시작할 수 있습니다.",systemImage:"info.circle")
                        .font(.caption).fixedSize(horizontal:false,vertical:true)
                }
            }
            Text("브라우저 로그인 완료 또는 재연결 시 이 그룹의 작업을 중단하고 Goal을 일시정지합니다. 창을 닫아도 전환은 계속됩니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            DisclosureGroup("재연결 시 작업 처리 방법") {
                Text("백그라운드 작업은 종료합니다. 직접 재연결하면 중단을 확인한 뒤 Codex를 정상 종료하고 확인된 상주 도구 호스트를 정리합니다. 셸이 없으면 같은 창의 복구 탭으로 대화를 옮깁니다. 대기 입력이 남으면 해당 터미널을 확인해주세요.")
                    .font(.caption).fixedSize(horizontal:false,vertical:true)
            }.font(.caption)
            if let speedEngine {
                let home = selected
                CodexSpeedPicker(title: "새 세션의 기본 속도", load: { try await speedEngine.codexDefaultSpeed(home: home) },
                                 apply: { try await speedEngine.codexDefaultSpeed(home: home, expected: $0, change: $1) })
                    .id(home)
            }
            serverDetails
            if let refreshTargets {
                Button("서버와 세션 연결 다시 확인",systemImage:"arrow.clockwise",action:refreshTargets)
                    .disabled(active || loading || startingLogin || reconnecting || preparingServer)
                    .help("이 Mac의 서버·세션 연결과 계정을 다시 읽습니다. 작업을 중단하거나 계정을 바꾸지 않습니다.")
            }
        }
    }
    @ViewBuilder private var connectionButtons:some View {
        if let reconnect {
            Button("저장된 로그인으로 재연결",action:reconnect)
                .disabled(active || loading || disabled || !canReconnect || (!inspectionStale && inspection?.savedIdentity?.authenticated==false))
                .help(canReconnect ? "선택한 그룹의 작업을 중단하고 같은 대화를 저장된 로그인으로 다시 연결합니다.":"선택한 그룹의 서버 연결을 먼저 확인해주세요.")
        }
    }
    @ViewBuilder private var loginButtons:some View {
        Button(hasLogin ? "브라우저에서 계정 변경…":"브라우저로 로그인",action:begin)
            .disabled(active || loading || (loginDisabled ?? disabled))
            .help((loginDisabled ?? disabled) ? "진행 중인 로그인·서버 전환이 끝난 뒤 로그인해주세요.":"선택한 Codex 홈에서 공식 브라우저 로그인을 시작합니다.")
        if active{Button("로그인 취소",action:cancel)}
        if loading{ProgressView().controlSize(.small).accessibilityLabel("Codex 홈 확인 중")}
    }
    private var hasLogin:Bool {
        inspection?.savedIdentity?.authenticated==true || inspection?.identity?.authenticated==true
    }
    private func accountRow(_ title:String,_ identity:CodexServerAccountIdentity?) -> some View {
        HStack(alignment:.firstTextBaseline,spacing:12) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width:84,alignment:.leading)
            if let identity {
                VStack(alignment:.leading,spacing:2) {
                    Text(identity.email ?? identity.provider).font(.callout.weight(.medium)).foregroundStyle(.primary)
                        .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    if identity.email != nil,let plan=identity.plan {
                        Text(identity.provider+" · "+plan).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
            } else {
                Text("확인하지 못함").foregroundStyle(.secondary)
            }
        }.accessibilityElement(children:.combine)
    }
    @ViewBuilder private var accountSummary:some View {
        if inspection != nil || inspectAccount != nil || connectedCount != nil {
            VStack(alignment:.leading,spacing:7) {
                HStack(alignment:.firstTextBaseline,spacing:8) {
                    if let connectedCount {
                        Label("연결된 세션 \(connectedCount)개",systemImage:"terminal")
                    }
                    if let inspection {
                        Text((inspectionStale ? "이전 확인 ":"확인 ")+inspection.observedAt.formatted(date:.omitted,time:.standard))
                            .monospacedDigit()
                    }
                    Spacer()
                    if let inspectAccount {
                        Button("현재 로그인 확인",systemImage:"arrow.clockwise",action:inspectAccount)
                            .disabled(loading || checkingAccount)
                            .help("선택한 그룹의 계정만 읽습니다. 자동 전환 설정과 무관하며 작업을 중단하거나 서버를 전환하지 않습니다.")
                    }
                }.font(.caption).foregroundStyle(.secondary)
                if let previewIdentity,checkingAccount {accountRow("연결 서버 계정",previewIdentity)}
                if let inspection {
                    if inspectionStale {
                        Text("마지막 확인 결과 · 현재 계정과 다를 수 있습니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    accountRow("연결 서버 계정",inspection.identity)
                    if inspection.comparison != .same && inspection.comparison != .signedOut {
                        accountRow("저장된 로그인",inspection.savedIdentity)
                    }
                    if !inspectionStale {
                        Label(inspection.detail,systemImage:inspection.comparison == .same ? "checkmark.circle":"info.circle")
                            .font(.caption).foregroundStyle(.primary).fixedSize(horizontal:false,vertical:true)
                    }
                }
                if checkingAccount {
                    HStack(spacing:6){ProgressView().controlSize(.small);Text(previewIdentity==nil ? "로그인 계정 확인 중…":"저장된 로그인과 비교 중…").font(.caption)}
                        .accessibilityElement(children:.combine)
                }
                if let inspectionError {
                    Label(inspectionError,systemImage:"exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
        }
    }
    @ViewBuilder private var serverDetails:some View {
        if checkingServer {
            HStack(spacing:6){ProgressView().controlSize(.small);Text("서버 상태 확인 중…").font(.caption)}
                .accessibilityElement(children:.combine)
        }
            if let state=serverStatus {
                VStack(alignment:.leading,spacing:8) {
                    Label {Text(state.detail).foregroundStyle(.primary)} icon: {
                        Image(systemName:state.phase == .running ? "checkmark.circle":"info.circle")
                    }.fixedSize(horizontal:false,vertical:true)
                    if let version=state.version {Text("Codex \(version)").font(.caption)}
                    if let enabled=state.autoStartEnabled {Text("일반 Codex 실행의 데몬 자동 시작 · \(enabled ? "켜짐":"꺼짐")").font(.caption)}
                    if state.canPrepare,let prepareServer {
                        Button(state.phase == .running ? "데몬 자동 시작 켜기":"관리형 서버 준비",systemImage:"server.rack",action:prepareServer)
                            .disabled(active || loading || disabled)
                            .help("선택한 홈의 데몬 자동 시작을 켜고, 서버가 없으면 준비합니다. 실행 중인 서버는 재시작하지 않습니다.")
                    }
                    if preparingServer {Label("관리형 서버 준비 중…",systemImage:"hourglass").accessibilityLabel("관리형 서버 준비 중")}
                    if state.phase == .running,(connectedCount ?? 0)==0 {
                        Text("서버는 실행 중이며 기존 Codex의 자동 연결을 확인합니다. 작업·Goal·질문·초안이 있으면 기다리고, 원본 셸과 대화를 확인한 세션은 같은 창에서 다시 연결합니다. 확인할 수 없는 경우 아래에 보류 이유를 표시합니다.")
                            .font(.caption).fixedSize(horizontal:false,vertical:true)
                    }
                    if [.missingCLI,.unsupported].contains(state.phase) {
                        Link(destination:URL(string:"https://developers.openai.com/codex/cli")!) {
                            Label("Codex 설치·업데이트 안내",systemImage:"arrow.up.right")
                        }.foregroundStyle(Color(nsColor:.linkColor))
                    }
                }.padding(.vertical,4)
            }
        if let serverObservedAt {
            Text("서버 확인 시각 · "+serverObservedAt.formatted(date:.omitted,time:.standard)).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func title(_ job: NativeCodexLoginState) -> String {
        switch job.phase {
        case "starting": return "브라우저 로그인 준비 중…"
        case "waiting": return "브라우저에서 로그인해주세요"
        case "verifying": return "로그인 완료 확인 중…"
        case "succeeded":
            if inspection?.comparison == .same,!inspectionStale {return "로그인 완료 · 연결 서버에서 같은 계정을 확인했습니다."}
            return "브라우저 로그인 완료 · 세션 적용 상태는 연결 서버 계정에서 확인하세요."
        default: return job.message ?? "로그인 상태를 확인해주세요."
        }
    }
}
