import SwiftUI
import AutoApproveCore

private struct CodexAccountLoginPresentation:Identifiable {
    let account:CodexSessionAccount
    var id:String {account.sessionID}
}

@MainActor struct CodexSessionAccountView: View {
    let engine:ApprovalEngine
    @Environment(\.automationWindowVisible) private var windowVisible
    let sessionID:String
    @State private var account:CodexSessionAccount?
    @State private var standalone:CodexStandaloneSession?
    @State private var standaloneMove:CodexStandaloneSession?
    @State private var detachPresentation:CodexAccountLoginPresentation?
    @State private var loading=false
    @State private var reconnecting=false
    @State private var observedAt:Date?
    @State private var accountHome: String?
    @State private var expanded = false
    @State private var refreshRequest = UUID()
    @State private var transition: Transition?
    private struct Transition: Equatable {
        let home: String
        let account: String
        let request: String?
        let phase: CodexAccountTransitionState.Phase
        var reconnecting: Bool { phase == .restarting || phase == .reconnecting }
    }
    @State private var error:String?
    @State private var loginPresentation:CodexAccountLoginPresentation?
    @State private var movePresentation:CodexAccountLoginPresentation?
    @State private var busy=false
    @State private var held=false
    @State private var serverLink:CodexSessionServerLink?
    @State private var linkingServer=false
    @State private var serverLinkError:String?
    var body:some View {
        if engine.snapshot.sessions.contains(where: { $0.id == sessionID && $0.phase != .ended }) {
            CodexSpeedPicker(title: "이 대화의 처리 속도", load: { try await engine.codexSessionSpeed(sessionID) },
                             apply: { try await engine.codexSessionSpeed(sessionID, expected: $0, change: $1) })
                .id(sessionID)
        }
        DisclosureGroup("로그인 계정 및 서버 설정", isExpanded: $expanded) {
            if expanded {
                CodexSessionAccountContent(account:account,loading:loading,error:error,disabled:busy || held || reconnecting,
                    refresh:{refreshRequest = UUID()},login:{if let account {loginPresentation = .init(account:account)}},reconnect:{
                        guard let account,!reconnecting else{return}
                        reconnecting=true
                        Task {
                            defer {reconnecting=false}
                            do {
                                _ = try await verifiedTargets(account)
                                try await engine.reconnectCodexLogin(home:account.target.home)
                                refreshRequest=UUID()
                            }
                            catch {self.error=error.localizedDescription}
                        }
                    },changeGroup:{
                        if let account {movePresentation = .init(account:account)}
                        else if let standalone {standaloneMove=standalone}
                    },standalone:standalone,makeIndependent:{if let account {detachPresentation = .init(account:account)}},
                    serverLink:serverLink,serverLinkError:serverLinkError,linkingServer:linkingServer,
                    verifyServerLink:{verifyServerLink()},observedAt:observedAt,reconnecting:reconnecting)
                    .padding(.horizontal,24).padding(.vertical,12)
                    .task(id: windowVisible && expanded ? refreshRequest : nil) {
                        guard windowVisible && expanded else { return }
                        let request = refreshRequest
                        guard transition?.reconnecting != true else { return }
                        while !Task.isCancelled && request == refreshRequest {
                            await load(request)
                            do {try await Task.sleep(for:.seconds(30))} catch {return}
                        }
                    }
                    .onReceive(engine.$codexAccountTransitionBusy){busy=$0}
                    .onReceive(engine.$codexAccountTransitionStates) { states in
                        held = states.values.contains(where: \.held)
                        let entry = states.first { home, state in
                            if let accountHome { return home == accountHome }
                            return state.witnesses.contains { "process:\($0.pid):\($0.started)" == sessionID }
                        }
                        let next = entry.map { Transition(home: $0.key, account: $0.value.account,
                                                          request: $0.value.loginRequestID, phase: $0.value.phase) }
                        guard transition != next else { return }
                        let wasReconnecting = transition?.reconnecting == true
                        transition = next
                        if next?.reconnecting == true {
                            account=nil;standalone=nil;serverLink=nil;error=nil;loading=true
                        }
                        if wasReconnecting || next?.reconnecting == true || next?.phase == .complete || next?.phase == .resuming {
                            refreshRequest = UUID()
                        }
                    }
                    .sheet(item:$movePresentation,onDismiss:{refreshRequest=UUID()}) {presentation in
                        CodexSessionMoveView(engine:engine,source:presentation.account,close:{movePresentation=nil})
                    }
                    .sheet(item:$standaloneMove,onDismiss:{refreshRequest=UUID()}) {source in
                        CodexSessionMoveView(engine:engine,standalone:source,close:{standaloneMove=nil})
                    }
                    .sheet(item:$detachPresentation,onDismiss:{refreshRequest=UUID()}) {presentation in
                        CodexSessionDetachView(engine:engine,source:presentation.account,close:{detachPresentation=nil})
                    }
                    .sheet(item:$loginPresentation,onDismiss:{refreshRequest=UUID()}) {presentation in
                            let account = self.account.flatMap { $0.target.home == presentation.account.target.home ? $0 : nil } ?? presentation.account
                            VStack(alignment:.leading,spacing:16) {
                                HStack {Text(account.individual ? "이 세션의 Codex 계정":"공유 Codex 계정").font(.title2.weight(.semibold));Spacer();Button("완료"){loginPresentation=nil}.keyboardShortcut(.cancelAction)}
                                ScrollView {
                                    VStack(alignment:.leading,spacing:16) {
                                        Text(account.individual ? "이 서버에 연결된 열린 세션은 1개입니다.":"같은 서버의 열린 Codex \(account.sharedSessions)개에 함께 적용됩니다.")
                                            .fixedSize(horizontal:false,vertical:true)
                                        CodexLoginSettings(accounts:engine.agentAccounts,targets:{try await verifiedTargets(account)},
                                            transitionEnabled:engine.codexAccountTransitionEnabled,transitionBusy:busy || held,completed:{refreshRequest = UUID()},startLogin:engine.startCodexBrowserLogin,preferredHome:account.target.home,
                                            reconnect:{home in
                                                _ = try await verifiedTargets(account)
                                                try await engine.reconnectCodexLogin(home:home)
                                            },inspectAccount:{try await engine.inspectCodexAccount(home:$0)},
                                            transitionStates:engine.codexAccountTransitionStates)
                                            .id(account.serverPID)
                                        Divider()
                                        CodexAccountTransitionSettings(enabled:engine.codexAccountTransitionEnabled,busy:busy,
                                            states:engine.codexAccountTransitionStates,notice:engine.codexAccountTransitionNotice,error:error,
                                            setEnabled:{value in do{try engine.setCodexAccountTransitionEnabled(value)}catch{self.error=error.localizedDescription}},
                                            check:{Task{await engine.checkCodexAccountTransitions()}},cancel:{home in do{try engine.cancelCodexAccountTransition(home:home)}catch{self.error=error.localizedDescription}})
                                    }.frame(maxWidth:.infinity,alignment:.leading)
                                }
                            }.padding(24).frame(width:600,height:660)
                    }
            }
        }
    }
    private func load(_ request: UUID) async {
        func isCurrent() -> Bool { !Task.isCancelled && request == refreshRequest }
        guard isCurrent() else { return }
        loading=true;serverLinkError=nil
        defer { if isCurrent() { loading=false } }
        do {
            let value=try await engine.codexSessionAccount(sessionID:sessionID)
            guard isCurrent() else { return }
            accountHome=value.target.home;account=value;standalone=nil;error=nil;observedAt=Date()
            if serverLink?.sessionID != value.sessionID || serverLink?.serverPID != value.serverPID {serverLink=nil}
        } catch is CancellationError {} catch {
            guard isCurrent() else { return }
            let accountError=error
            account=nil;serverLink=nil
            do {
                let value=try await engine.codexStandaloneSession(sessionID:sessionID)
                guard isCurrent() else { return }
                accountHome=value.home;standalone=value;self.error=nil
            }catch is CancellationError {}catch {
                guard isCurrent() else { return }
                standalone=nil;self.error=accountError.localizedDescription
            }
        }
    }
    private func verifyServerLink() {
        guard !linkingServer else{return}
        linkingServer=true;serverLinkError=nil
        Task { @MainActor in
            defer{linkingServer=false}
            do {
                let value=try await engine.codexSessionServerLink(sessionID:sessionID)
                try Task.checkCancellation()
                if account?.sessionID == value.sessionID, account?.serverPID == value.serverPID { serverLink=value }
            } catch is CancellationError {} catch {serverLink=nil;serverLinkError=error.localizedDescription}
        }
    }
    private func verifiedTargets(_ expected:CodexSessionAccount) async throws -> [CodexAccountTransitionTarget] {
        let fresh=try await engine.codexSessionAccount(sessionID:sessionID)
        guard fresh.sessionID==expected.sessionID,fresh.serverPID==expected.serverPID,
              fresh.target.home==expected.target.home,fresh.target.witnesses==expected.target.witnesses,
              fresh.sharedSessions==expected.sharedSessions,fresh.identity==expected.identity else {
            throw AppError.message("계정이나 공유 세션 수가 바뀌었습니다. 창을 닫고 계정을 새로 확인해주세요.")
        }
        return [fresh.target]
    }
}

struct CodexSessionAccountContent:View {
    let account:CodexSessionAccount?
    let loading:Bool
    let error:String?
    let disabled:Bool
    let refresh:()->Void
    let login:()->Void
    let reconnect:()->Void
    var changeGroup:(()->Void)?=nil
    var standalone:CodexStandaloneSession?=nil
    var makeIndependent:(()->Void)?=nil
    var serverLink:CodexSessionServerLink?=nil
    var serverLinkError:String?=nil
    var linkingServer=false
    var verifyServerLink:(()->Void)?=nil
    var observedAt:Date?=nil
    var reconnecting=false
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Label("연결 서버 계정",systemImage:"person.crop.circle").font(.callout.weight(.semibold))
                Spacer()
                if let observedAt,account != nil {
                    Text((loading ? "이전 확인 ":"확인 ")+observedAt.formatted(date:.omitted,time:.standard))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Button(action:refresh){Image(systemName:"arrow.clockwise")}.buttonStyle(.borderless)
                    .accessibilityLabel("이 세션의 연결 계정 새로 확인").disabled(loading)
                if loading {ProgressView().controlSize(.small).accessibilityLabel("연결 계정 확인 중")}
            }
            if let account {
                Label(account.loginGroupName ?? "기존 Codex 홈",systemImage:"folder")
                    .font(.caption).foregroundStyle(.secondary).help(account.target.home)
                    .accessibilityLabel("로그인 그룹: \(account.loginGroupName ?? "기존 Codex 홈")")
                    .fixedSize(horizontal:false,vertical:true)
                Text(account.identity.email ?? account.identity.provider).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                Text([account.identity.provider,account.identity.plan,account.individual ? "열린 세션 1개":"\(account.sharedSessions)개 세션 공유"].compactMap{$0}.joined(separator:" · "))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if let server=account.serverPID,server>0 {
                    Text("연결 서버 · Codex app-server (PID \(String(server)))")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true)
                }
                if let serverLink,serverLink.sessionID==account.sessionID {
                    Label("서버 전체 연결 확인됨 · Codex 창 \(serverLink.clientCount)개 / 접속 \(serverLink.serverConnectionCount)개",systemImage:"checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Text("이 세션의 접속 ID #\(serverLink.connectionID)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("서버 세대 \(serverLink.serverGeneration) · 백엔드 \(serverLink.logicalBackendID)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        .fixedSize(horizontal:false,vertical:true)
                }
                if let serverLinkError {
                    Label("세션 서버 연결 상세를 확인하지 못했습니다: \(serverLinkError)",systemImage:"exclamationmark.circle")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                ViewThatFits(in:.horizontal) {
                    HStack {buttons(account)}
                    VStack(alignment:.leading,spacing:8){buttons(account)}
                }
                if !account.individual {
                    Text("개별 계정으로 쓰려면 Codex 홈·서버를 분리해야 합니다. 이 서버의 로그인 변경은 공유 세션 전체에 적용됩니다.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
            }else if let standalone {
                Label("독립 실행",systemImage:"person.crop.circle").font(.callout.weight(.medium))
                Text("공유 app-server 없이 실행 중입니다. 현재 대화를 유지하며 로그인 그룹에 연결할 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Text(standalone.home).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                Text(CodexFeatureSupport.canAttachOpenStandaloneSessions
                     ? "현재 대화 ID와 로그인 홈을 확인한 뒤 원래 터미널에서 다시 연결합니다."
                     : CodexFeatureSupport.standaloneAttachmentUnavailable)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if let changeGroup {
                    Button("로그인 그룹에 연결…",action:changeGroup).disabled(disabled || loading || !CodexFeatureSupport.canMoveOpenSessions)
                        .help(CodexFeatureSupport.canMoveOpenSessions ? "현재 대화를 대상 그룹의 서버에 연결합니다.":CodexFeatureSupport.sessionMoveUnavailable)
                }
            } else if error==nil {Text("이 세션이 연결된 서버에서 계정을 확인합니다…").font(.caption).foregroundStyle(.secondary)}
            if account != nil && !CodexFeatureSupport.canMoveOpenSessions {
                Text(CodexFeatureSupport.sessionMoveUnavailable)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if let error {Label(error,systemImage:"exclamationmark.circle").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    @ViewBuilder private func buttons(_ account:CodexSessionAccount) -> some View {
        Button(account.individual ? "이 세션 계정 로그인":"공유 계정 로그인 (\(account.sharedSessions)개 세션)",action:login)
            .disabled(loading).help("연결된 계정의 로그인과 전환 진행 상태를 확인합니다.")
        if let verifyServerLink {
            Button(linkingServer ? "연결 확인 중…":CodexFeatureSupport.canInspectAllClientConnections ? "전체 서버 연결 확인":"전체 접속 목록 (미지원)",systemImage:"point.3.connected.trianglepath.dotted",action:verifyServerLink)
                .disabled(disabled || loading || linkingServer || !CodexFeatureSupport.canInspectAllClientConnections)
                .help(CodexFeatureSupport.connectionInventoryUnavailable)
        }
        Button(reconnecting ? "재연결 중…":"저장된 로그인으로 재연결",action:reconnect).disabled(disabled || loading)
            .help("같은 서버의 진행 중인 작업에 중단을 요청하고 저장된 로그인으로 재연결합니다.")
        if let changeGroup {
            Button("로그인 그룹 변경…",action:changeGroup).disabled(disabled || loading || !CodexFeatureSupport.canMoveOpenSessions)
                .help(CodexFeatureSupport.canMoveOpenSessions ? "같은 대화 ID와 그룹 정보를 유지해 다른 로그인 홈으로 옮깁니다.":CodexFeatureSupport.sessionMoveUnavailable)
        }
        if let makeIndependent {
            Button("독립 실행으로 분리…",action:makeIndependent).disabled(disabled || loading || !CodexFeatureSupport.canMoveOpenSessions)
                .help(CodexFeatureSupport.canMoveOpenSessions ? "선택한 세션에 전용 로그인 홈과 서버를 만듭니다.":CodexFeatureSupport.sessionMoveUnavailable)
        }
    }
}
