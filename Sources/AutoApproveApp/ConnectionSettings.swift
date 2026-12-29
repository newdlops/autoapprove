import SwiftUI
import Combine
import AppKit
import AutoApproveCore

@MainActor struct ConnectionSettings: View {
    let engine: ApprovalEngine
    let notifications: QuestionNotifications
    @StateObject private var viewUpdates = WindowViewUpdates()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var busy = false
    @State private var chromeStatus = "연결 확인 전"
    @State private var chromeBusy = false
    @State private var helperAvailable = false
    @State private var agyInstalled = AgyHookInstaller.isInstalled()
    @State private var notice: String?
    @State private var questionDelayText = ""
    @State private var questionDelayError: String?
    @State private var groupTTLText = ""
    @State private var groupTTLError: String?
    @State private var keepAwakeBusy = false
    @State private var keepAwakeError: String?
    @State private var mouseActivityError: String?
    @State private var codexProgressError:String?
    @State private var agyHoldResetError: String?
    @State private var terminalWindowSharingAllowed = false
    @State private var screenControlAllowed=false
    @State private var terminalInputStatus = TerminalInputStatus.notInstalled
    @State private var terminalInputBusy = false
    @State private var terminalInputError: String?
    private var questionDelayValue: Int? { Int(questionDelayText.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var validQuestionDelay: Bool { questionDelayValue.map(EngineSnapshot.questionNotificationDelayRange.contains) ?? false }
    private var groupTTLMinutes: Int? {
        guard let value = Int(groupTTLText.trimmingCharacters(in: .whitespacesAndNewlines)),
              ApprovalEngine.groupMessageTTLMinutesRange.contains(value) else { return nil }
        return value
    }
    private var helper: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/autoapprove").path }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text("연결 설정").font(.title2.weight(.semibold)); Spacer(); Button("완료") { dismiss() }.keyboardShortcut(.defaultAction).help("연결 설정 창을 닫습니다. ⌘W로도 닫을 수 있습니다.") }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    section("그룹 메시지", icon: "tray", status: "미확인 메시지 만료 · 현재 \(engine.groupMessageTTLMinutes)분") {
                        Text("보낸 뒤 이 시간 동안 수신이 확인되지 않으면 다시 전달하지 않습니다. 원문은 기록에 남습니다. 기존 미확인 메시지에도 적용됩니다.")
                        HStack(spacing: 8) {
                            Text("만료 시간").foregroundStyle(.primary)
                            Spacer()
                            TextField("분", text: $groupTTLText)
                                .textFieldStyle(.roundedBorder).frame(width: 80)
                                .accessibilityLabel("미확인 그룹 메시지 만료 시간(분)")
                                .help("1~10,080분으로 입력합니다. 기본값은 120분입니다.")
                                .onSubmit { saveGroupTTL() }
                            Text("분")
                            Button("적용") { saveGroupTTL() }
                                .disabled(groupTTLMinutes == nil || groupTTLMinutes == engine.groupMessageTTLMinutes)
                                .help("입력한 만료 시간을 이 Mac에 저장합니다.")
                        }
                        if let groupTTLError {
                            Label(groupTTLError, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        } else if groupTTLMinutes == nil {
                            Text("1~10,080분으로 입력해주세요.").foregroundStyle(.red)
                        }
                    }
                    Divider()
                    RemoteAccessSettings(engine: engine)
                    Divider()
                    if engine.networkIsolated {
                        Label("네트워크 격리 모드에서는 외부 접속을 사용할 수 없습니다. 위에서 격리를 끄면 다시 설정할 수 있습니다.", systemImage: "lock.shield")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        TunnelSettings(engine: engine)
                    }
                    Divider()
                    section("tmux로 같은 터미널 공유", icon: "terminal", status: engine.snapshot.health.screen(.tmux).status) {
                        TmuxSharingSettings(installed: TmuxRelay.executable != nil, health: engine.snapshot.health.screen(.tmux),
                            command: TmuxRelay.startCommand,
                            connect: { Task { await engine.connectScreenHost(.tmux) } },
                            disconnect: { engine.disconnectScreenHost(.tmux) })
                    }
                    Divider()
                    section("터미널 중계·화면 공유", icon: "display", status: "기본은 터미널 중계 · 화면 보기와 조작은 선택 사항입니다.") {
                        TerminalSharingSettings(screenAllowed: terminalWindowSharingAllowed, inputStatus: terminalInputStatus,
                            inputBusy: terminalInputBusy, inputError: terminalInputError,controlAllowed:screenControlAllowed,
                            screenAction: requestTerminalScreenSharing, inputAction: requestTerminalInput,controlAction:requestScreenControl)
                    }
                    Divider()
                    section("질문 · 작업 완료 알림", icon: "bell", status: notifications.status) {
                        Text("질문이 설정한 시간 동안 미응답 상태로 남거나 작업이 끝나면 알립니다. 그 전에 처리된 질문은 알리지 않습니다. 같은 질문·완료는 한 번만 알리며, 알림을 누르면 해당 터미널을 엽니다.")
                        HStack(spacing: 8) {
                            Text("질문 대기 시간").foregroundStyle(.primary)
                            Spacer()
                            TextField("초", text: $questionDelayText)
                                .textFieldStyle(.roundedBorder).frame(width: 72)
                                .accessibilityLabel("질문 알림 대기 시간(초)")
                                .help("1~3600초로 입력하고 적용하세요. 기본값은 10초입니다.")
                                .onSubmit { saveQuestionDelay() }
                            Text("초")
                            Button("적용") { saveQuestionDelay() }
                                .disabled(!validQuestionDelay || questionDelayValue == engine.snapshot.questionNotificationDelay)
                                .help("대기 중인 질문과 새 질문에 적용하고 앱 재실행 후에도 유지합니다.")
                        }
                        if let questionDelayError {
                            Label(questionDelayError, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        } else if !questionDelayText.isEmpty && !validQuestionDelay {
                            Label("1~3600초의 숫자로 입력해주세요.", systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        } else {
                            Text("현재 \(engine.snapshot.questionNotificationDelay)초 · 기본 10초 · 작업 완료 알림은 별도로 유지합니다.").font(.caption)
                        }
                        Text("완료 알림은 Claude 훅과 Codex 완료 기록을 사용합니다. 처음부터 대기 중인 세션·중단·프로세스 종료는 완료로 알리지 않습니다.").font(.caption)
                        HStack {
                            if notifications.authorization == .notDetermined {
                                Button("알림 허용") { Task { await notifications.requestAuthorization() } }
                                    .disabled(notifications.busy)
                                    .help(notifications.busy ? "알림 권한을 확인하고 있습니다. macOS 권한 창이 열렸다면 응답해주세요." : "질문·작업 완료 알림과 소리를 허용하는 macOS 권한 창을 엽니다.")
                            }
                            Button("시스템 알림 설정") { notifications.openSettings() }
                                .help("macOS 알림 설정에서 AutoApprove의 배너·소리·미리보기를 변경합니다.")
                        }
                        Text("배너와 소리는 macOS 알림·집중 모드 설정을 따릅니다.").font(.caption)
                        if let error = notifications.error {
                            Text(error).foregroundStyle(.red)
                            Button("알림 다시 확인") { Task { await notifications.retryDelivery() } }
                                .disabled(notifications.busy).help(notifications.busy ? "알림 권한과 전송 상태를 확인하고 있습니다." : "알림 권한을 확인하고 전송에 실패한 알림을 다시 보냅니다.")
                        }
                    }
                    Divider()
                    keepAwakeSection
                    Divider()
                    section("Codex 진척 확인",icon:"clock.arrow.circlepath",status:"진척 신호가 없으면 30분 뒤 확인합니다.") {
                        Toggle("이 Mac의 Codex 자동 진행 확인",isOn:Binding(get:{engine.snapshot.codexProgressRecoveryEnabled != false},set:{enabled in
                            do {try engine.setCodexProgressRecoveryEnabled(enabled);codexProgressError=nil} catch {codexProgressError=error.localizedDescription}
                        }))
                        Text("자동 승인이 켜진 기본 Terminal의 Codex가 대상입니다. Esc를 한 번 보내고 빈 입력창을 확인한 뒤 진행 상황 보고와 이어가기를 요청합니다. 사용자 입력·승인 대기·연결 끊김 상태에서는 진행하지 않습니다.").font(.caption).fixedSize(horizontal:false,vertical:true)
                        if let codexProgressError {Text(codexProgressError).foregroundStyle(.red).font(.caption)}
                    }
                    Divider()
                    section("마우스 활동 유지", icon: "computermouse", status: "켜 두면 1분마다 신호를 보냅니다.") {
                        MouseActivitySettings(status: engine.snapshot.mouseActivity ?? MouseActivityStatus(enabled: false, phase: .off, detail: "마우스 신호가 꺼져 있습니다."),
                            error: mouseActivityError, setEnabled: { enabled in
                                do { try engine.setMouseActivity(enabled); mouseActivityError = nil }
                                catch { mouseActivityError = error.localizedDescription }
                            }, requestPermission: {
                                engine.requestMouseActivityPermission()
                                if engine.snapshot.mouseActivity?.phase == .permission { openPrivacySettings("Privacy_Accessibility") }
                            })
                    }
                    Divider()
                    screenSection(.terminal, icon: "terminal",
                        text: "실행 중인 탭을 연결해 요청을 읽고 해당 탭에만 승인 입력을 전달합니다. 한 번 연결하면 앱을 다시 실행해도 연결을 복원합니다. 처음 연결할 때 macOS의 자동화 권한을 허용해주세요.")
                    Divider()
                    screenSection(.iterm, icon: "apple.terminal",
                        text: "iTerm2 세션을 연결해 요청을 읽고 해당 세션에만 승인 입력을 전달합니다. 분할 창도 세션별로 구분합니다. 한 번 연결하면 앱을 다시 실행해도 연결을 복원합니다. 처음 연결할 때 iTerm2 자동화 권한을 허용해주세요.")
                    Divider()
                    screenSection(.orca, icon: "square.grid.2x2",
                        text: "Orca에 포함된 명령줄 도구로 각 터미널의 현재 화면을 읽고 해당 터미널에만 승인 입력을 전달합니다. 별도 권한은 필요하지 않으며 Orca가 실행 중이어야 합니다. tmux 안의 세션은 위의 tmux 연결을 사용합니다.")
                    Divider()
                    section("Antigravity (agy)", icon: "terminal", status: engine.snapshot.health.agyHoldReason != nil ? "자동 승인 보류됨" : (agyInstalled ? "훅 설치됨" : "훅 미설치")) {
                        Text("실행 중인 agy 터미널의 대화 ID와 작업 상태를 세션 그룹에 연결합니다.")
                        if let agyHold = engine.snapshot.health.agyHoldReason {
                            Label(agyHold, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            Button("agy 자동 승인 보류 해제") {
                                do {
                                    try engine.resetAgyApprovalHold()
                                    agyHoldResetError = nil
                                    notice = "agy 자동 승인 보류를 해제했습니다. 열려 있는 agy 세션은 다음 대기 상태 확인 후 자동 승인이 적용됩니다."
                                } catch {
                                    agyHoldResetError = error.localizedDescription
                                }
                            }
                            .help("이전 비정상 종료나 저장 오류로 보류된 agy 자동 승인을 초기화하고 다시 활성화합니다. 기존에 열려 있던 승인 창은 자동으로 승인하지 않습니다.")
                            if let agyHoldResetError {
                                Text(agyHoldResetError).foregroundStyle(.red).font(.caption).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Button(agyInstalled ? "agy 훅 제거" : "agy 훅 설치") {
                            do {
                                try AgyHookInstaller.update(executable: agyInstalled ? nil : helper, home: engine.paths.directory.path)
                                agyInstalled = AgyHookInstaller.isInstalled()
                                notice = agyInstalled ? "설치했습니다. 상태가 표시되지 않으면 agy 세션을 다시 열어주세요." : "agy 훅을 제거했습니다."
                            } catch { notice = error.localizedDescription }
                        }.disabled(!agyInstalled && !helperAvailable)
                    }
                    Divider()
                    section("Claude Code", icon: "bolt.horizontal", status: engine.snapshot.health.claude) {
                        Text("Terminal·iTerm2·Orca·VS Code 등 모든 터미널에서 권한 요청을 직접 받습니다. 기존 설정을 백업하고 AutoApprove 훅만 추가합니다.")
                        HStack {
                            Button("Claude 훅 설치") {
                                do { try engine.installClaude(executable: helper); notice = "설치했습니다. Claude의 다음 이벤트를 기다립니다. 연결되지 않으면 /hooks에서 설정을 확인하거나 대화를 이어하기 해주세요." }
                                catch { notice = error.localizedDescription }
                            }.disabled(!helperAvailable)
                                .help(helperAvailable ? "기존 Claude 설정을 백업하고 AutoApprove의 권한 요청·작업 이벤트 훅을 추가합니다." : "앱에 포함된 연결 도구를 찾지 못했습니다. 패키징된 AutoApprove 앱에서 설치하세요.")
                            Button("훅 제거") { do { try engine.removeClaude(); notice = "AutoApprove 훅만 제거했습니다." } catch { notice = error.localizedDescription } }
                                .help("Claude 설정에서 AutoApprove가 추가한 훅을 제거합니다. 다른 훅은 유지합니다.")
                        }
                        Text("앱이 꺼져 있으면 원래 Claude 승인 흐름을 따릅니다.").font(.caption)
                    }
                    Divider()
                    section("Chrome · Codex", icon: "globe", status: chromeStatus) {
                        Text("허용한 사이트에서 Codex가 대화별 그룹에 백그라운드 탭을 엽니다.")
                        HStack {
                            Button("Chrome 확장 설치…") {
                                do {
                                    let folder = try ChromeBridge.install(helper: helper)
                                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                                    chromeStatus = "설치 파일 준비 완료 · Chrome에서 폴더를 선택하세요."
                                } catch { chromeStatus = error.localizedDescription }
                            }.disabled(!helperAvailable || chromeBusy)
                            .help(helperAvailable ? "연결 도구를 등록하고 Finder에서 확장 폴더를 표시합니다." : "패키징된 앱에서 설치할 수 있습니다.")
                            Button("연결 확인") {
                                chromeBusy = true
                                chromeStatus = "확장 응답을 기다리는 중…"
                                Task {
                                    do {
                                        try await Task.detached { try ChromeBridge.check() }.value
                                        chromeStatus = "Chrome 확장 연결됨"
                                    } catch { chromeStatus = error.localizedDescription }
                                    chromeBusy = false
                                }
                            }.disabled(chromeBusy)
                        }
                        Text("chrome://extensions 에서 개발자 모드를 켜고 ‘압축해제된 확장 프로그램을 로드합니다’를 눌러 ChromeBridge 폴더를 선택하세요. 업데이트할 때는 확장을 새로고침하세요.")
                            .font(.caption).textSelection(.enabled)
                        Text("사용할 사이트에서 확장 아이콘을 눌러 접근을 허용하세요. 다시 누르면 해제됩니다.").font(.caption)
                    }
                    Divider()
                    section("VS Code·Cursor", icon: "chevron.left.forwardslash.chevron.right", status: engine.snapshot.health.vscode) {
                        Text("AutoApprove Bridge가 같은 원본 터미널에 화면과 입력을 연결합니다. 이미 실행 중인 명령은 휴대폰의 원본 연결 버튼으로 해당 창을 공유합니다. 새로 시작한 명령의 출력 연결은 앱이 재실행되어도 유지됩니다.")
                        Button("편집기 확장 설치") { installExtension() }.disabled(busy)
                            .help(busy ? "현재 연결 작업이 끝날 때까지 기다려주세요." : "설치된 VS Code·Cursor 계열 편집기에 앱의 AutoApprove Bridge를 설치합니다.")
                    }
                    Divider()
                    section("Codex", icon: "command", status: engine.snapshot.health.codex) {
                        Text("연결된 원본 터미널의 승인 화면을 감지합니다. 휴대폰에서 같은 실행 세션에 직접 입력할 수 있으며 새 CLI를 만들지 않습니다.")
                        Button {openWindow(id:"accounts")} label: {Label("계정·로그인 열기",systemImage:"person.crop.circle")}
                            .help("메인 창 상단의 계정 아이콘에서도 바로 열 수 있습니다. ⌘⇧L")
                    }
                    if let notice {
                        Label(notice, systemImage: "info.circle").font(.callout).foregroundStyle(.primary).textSelection(.enabled)
                            .help(notice)
                    }
                }.padding(24)
            }
        }.frame(width: 600, height: 660)
            .windowUpdates(viewUpdates, sources: [
                engine.$snapshot.map(\.health).windowChanges,
                engine.$snapshot.map(\.keepAwake).windowChanges,
                engine.$snapshot.map(\.mouseActivity).windowChanges,
                engine.$snapshot.map(\.questionNotificationDelay).windowChanges,
                engine.$snapshot.map(\.codexProgressRecoveryEnabled).windowChanges,
                engine.$networkIsolated.windowChanges,
                engine.groupMessageTTLChanges.eraseToAnyPublisher(),
                notifications.objectWillChange.eraseToAnyPublisher()
            ])
            .onAppear {
                refreshHelperAvailability()
                questionDelayText = String(engine.snapshot.questionNotificationDelay)
                groupTTLText = String(engine.groupMessageTTLMinutes)
                refreshTerminalPermissions()
            }
            .onChange(of: groupTTLText) { _, _ in groupTTLError = nil }
            .refreshOnWindowActivation(visible: viewUpdates.isVisible) {
                refreshHelperAvailability()
                refreshTerminalPermissions()
            }
            .onChange(of: questionDelayText) { _, _ in questionDelayError = nil }
    }
    private func refreshHelperAvailability() {
        helperAvailable = FileManager.default.isExecutableFile(atPath: helper)
    }
    private func saveQuestionDelay() {
        guard let seconds = questionDelayValue, validQuestionDelay else {
            questionDelayError = "질문 알림 대기 시간은 1~3600초로 입력해주세요."
            return
        }
        do {
            try engine.setQuestionNotificationDelay(seconds)
            questionDelayText = String(seconds); questionDelayError = nil
        } catch { questionDelayError = "저장하지 못했습니다. \(error.localizedDescription)" }
    }
    @ViewBuilder private var keepAwakeSection: some View {
        let status = engine.snapshot.keepAwake
        section("앱이 켜진 동안 계속 작업", icon: "laptopcomputer",
                status: keepAwakeBusy ? "적용하고 있습니다. 관리자 암호 창이 열리면 입력해주세요." : status?.detail ?? "꺼져 있습니다.") {
            KeepAwakeSettings(status:status,busy:keepAwakeBusy,error:keepAwakeError,setEnabled:setKeepAwake,removeRule:removeKeepAwakeRule,
                openLockSettings:{if let url=URL(string:"x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension") {NSWorkspace.shared.open(url)}})
        }
    }
    private func setKeepAwake(_ enabled: Bool) {
        keepAwakeBusy = true; keepAwakeError = nil
        Task {
            do { try await engine.setKeepAwake(enabled) } catch { keepAwakeError = error.localizedDescription }
            keepAwakeBusy = false
        }
    }
    private func removeKeepAwakeRule() {
        keepAwakeBusy = true; keepAwakeError = nil
        Task {
            do { try await engine.removeKeepAwakeRule() } catch { keepAwakeError = error.localizedDescription }
            keepAwakeBusy = false
        }
    }
    @ViewBuilder private func screenSection(_ host: ScreenHost, icon: String, text: String) -> some View {
        let health = engine.snapshot.health.screen(host)
        section(host.title, icon: icon, status: health.status) {
            Text(text)
            HStack {
                Button(health.connected ? "다시 연결" : "\(host.title) 연결") { busy = true; Task { await engine.connectScreenHost(host); busy = false } }.disabled(busy || health.connecting)
                    .help(busy || health.connecting ? "연결 상태를 확인하고 있습니다." : "\(host == .terminal ? "macOS Terminal" : host.title)의 Claude Code·Codex 탭을 연결합니다. 허용한 연결은 앱 재실행 후 복원됩니다.")
                Button("연결 해제") { engine.disconnectScreenHost(host) }.disabled(!health.requested)
                    .help(health.requested ? "\(host.title) 화면 감지와 승인 입력을 중단합니다. 다시 연결하기 전까지 해제 상태를 유지합니다." : "현재 \(host.title) 연결이 꺼져 있습니다.")
            }
        }
    }
    private func refreshTerminalPermissions() {
        terminalWindowSharingAllowed = TerminalWindowCapture.screenPermissionGranted
        terminalInputStatus = TerminalInputClient.shared.state
        screenControlAllowed=RemoteScreenControl.permissionGranted
    }
    private func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }
    private func requestTerminalScreenSharing() {
        if terminalWindowSharingAllowed { openPrivacySettings("Privacy_ScreenCapture") }
        else {
            _ = TerminalWindowCapture.requestScreenPermission(); refreshTerminalPermissions()
            notice = "macOS 설정에서 AutoApprove의 화면 공유를 허용해주세요. macOS가 재시작을 요청하면 앱을 다시 연 뒤 휴대폰에서 원본 터미널을 연결하세요."
        }
    }
    private func requestScreenControl() {
        if !screenControlAllowed {_ = RemoteScreenControl.requestPermission();refreshTerminalPermissions()}
        openPrivacySettings("Privacy_Accessibility")
        if !screenControlAllowed {notice="손쉬운 사용에서 AutoApprove를 허용한 뒤 웹의 공유 화면에서 조작하기를 눌러주세요."}
    }
    private func requestTerminalInput() {
        terminalInputError = nil
        _ = TerminalKeyboard.requestPermission()
        TerminalInputClient.shared.refreshIfNeeded(force: true)
        refreshTerminalPermissions()
        if !terminalInputStatus.available { openPrivacySettings("Privacy_Accessibility") }
    }
    private func saveGroupTTL() {
        guard let minutes = groupTTLMinutes else { return }
        do {
            try engine.setGroupMessageTTLMinutes(minutes)
            groupTTLText = String(minutes)
            groupTTLError = nil
            notice = "미확인 그룹 메시지 만료 시간을 \(minutes)분으로 저장했습니다."
        } catch {
            groupTTLError = error.localizedDescription
        }
    }

    @ViewBuilder private func section<Content: View>(_ title: String, icon: String, status: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.headline)
                .help("\(title) 연결 상태: \(status)")
            Text(status).font(.callout.weight(.medium)).textSelection(.enabled)
            content().font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func installExtension() {
        guard let vsix = Bundle.main.url(forResource: "autoapprove-bridge", withExtension: "vsix") else { notice = "확장 파일이 없습니다. README의 확장 빌드 명령을 먼저 실행해주세요."; return }
        let editors = [
            ("VS Code", "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"),
            ("VS Code Insiders", "/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/bin/code-insiders"),
            ("Cursor", "/Applications/Cursor.app/Contents/Resources/app/bin/cursor"),
            ("Windsurf", "/Applications/Windsurf.app/Contents/Resources/app/bin/windsurf"),
            ("VSCodium", "/Applications/VSCodium.app/Contents/Resources/app/bin/codium")
        ].filter { FileManager.default.isExecutableFile(atPath: $0.1) }
        guard !editors.isEmpty else { notice = "Applications 폴더에서 지원하는 편집기를 찾지 못했습니다."; return }
        busy = true
        Task {
            let results = await Task.detached { editors.map { name, cli -> String in
                do {
                    let result = try CommandRunner.run(cli, ["--install-extension", vsix.path, "--force"], timeout: 45)
                    return result.status == 0 ? "\(name): 설치됨" : "\(name): \(result.error)"
                } catch { return "\(name): \(error.localizedDescription)" }
            } }.value
            notice = results.joined(separator: "\n") + "\n이미 열려 있는 편집기는 새 확장을 사용하려면 창 새로고침이 필요할 수 있습니다. 실행 중인 터미널의 작업을 확인한 뒤 진행하세요."
            busy = false
        }
    }
}
