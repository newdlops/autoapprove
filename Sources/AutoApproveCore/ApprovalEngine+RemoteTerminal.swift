import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    func remoteGeneration(_ session: AgentSession, host: ScreenHost) -> String {
        "\(host.rawValue):\(session.id):\(session.pid):\(session.started):\(session.tty):\(session.screenHandle ?? "")"
    }
    func invalidateRemoteRead(_ id: String) {
        textObservationFlights.removeValue(forKey: id); textObservationFrames.removeValue(forKey: id)
        cancelRemoteInitialRead(id)
        // A concurrent reader still owns its token; do not turn a valid live read into a disconnect.
        if remoteScreenReads[id]?.observedAt != nil { remoteScreenReads[id]?.observedAt = .distantPast }
        remoteTerminalChanges[id]?.notify()
    }
    func cancelRemoteInitialRead(_ id: String) {
        if let pending = remoteInitialReads.removeValue(forKey:id) {
            if pending.read.observedAt == nil { RemoteTerminalPerformance.shared.increment(.abandonedInitialReads) }
            pending.read.task.cancel()
        }
    }
    func initialReadChangeError(sessionID: String, host: ScreenHost, generation: String) -> RemoteHTTPError {
        if !remoteInputStopped, let current = sessions[sessionID], remoteGeneration(current,host:host) == generation, remoteCanRead(current) {
            return RemoteHTTPError(409,"화면 연결이나 입력 상태가 바뀌었습니다. 최신 화면을 다시 확인해주세요.",diagnostics:["failureKind":"observationChanged"])
        }
        return RemoteHTTPError(409,"원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.")
    }
    func releaseRemoteInitialRead(_ id: String, token: UUID, waiter: UUID) {
        guard remoteInitialReads[id]?.read.token == token else { return }
        remoteInitialReads[id]?.waiters.remove(waiter)
        if remoteInitialReads[id]?.waiters.isEmpty == true { cancelRemoteInitialRead(id) }
    }

    /// A source-specific adapter may register only a verified exact native window.
    /// The capture service still checks selected metadata, immutable owner and CLI identity.
    public func setNativeWindowCapture(sessionID: String, capture: TerminalWindowCapture?) {
        verifiedWindowCaptures.removeValue(forKey: sessionID)?.invalidate()
        if let capture { verifiedWindowCaptures[sessionID] = capture }
        remoteFrames.removeValue(forKey: sessionID)
    }
    func nativeBridgeBinding(_ session: AgentSession, requireWindowIdentity: Bool = false) -> NativeBridgeBinding? {
        guard session.terminal == .vscode, let peerID = session.bridgeID, peers[peerID] != nil,
              let terminalID = session.terminalID,
              let registration = bridges[peerID]?.first(where: { $0["id"] as? String == terminalID }),
              let windowVersion = registration["nativeWindowVersion"] as? Int, windowVersion >= 0,
              !requireWindowIdentity || windowVersion >= 2,
              (registration["remoteInputVersion"] as? Int ?? 0) >= 3,
              let number = registration["ownerPID"] as? Int, let ownerPID = Int32(exactly: number), ownerPID > 0,
              let generation = registration["nativeGeneration"] as? String, !generation.isEmpty, generation.utf8.count <= 256,
              let name = registration["name"] as? String, name.utf8.count <= 4096,
              let windowToken = registration["windowToken"] as? String, windowToken.utf8.count == 36, UUID(uuidString: windowToken) != nil,
              !requireWindowIdentity || bridges[peerID]?.filter({ $0["name"] as? String == name }).count == 1,
              let owner = bridgeOwnerBundle(ownerPID) else { return nil }
        return NativeBridgeBinding(peerID: peerID, terminalID: terminalID, generation: generation, ownerPID: ownerPID,
            ownerBundleID: owner, terminalName: name, windowToken: windowToken, selected: registration["selected"] as? Bool == true)
    }
    private func nativeBridgeGeneration(_ binding: NativeBridgeBinding) -> String {
        "\(binding.peerID):native:\(binding.terminalID):\(binding.generation):\(binding.ownerPID):\(binding.windowToken)"
    }
    func nativeIdentity(_ session: AgentSession) -> @Sendable () throws -> Bool {
        let reader = singleProcessReader, pid = session.pid, started = session.started, tty = session.tty.replacingOccurrences(of: "/dev/", with: ""), agent = session.agent.rawValue
        return {
            try reader(pid).contains { $0.pid == pid && $0.started == started && $0.tty == tty && $0.agent?.rawValue == agent && $0.isForeground }
        }
    }
    func nativeWindowCapture(for session: AgentSession) -> TerminalWindowCapture? {
        if let verified = verifiedWindowCaptures[session.id] { return verified }
        if let host = ScreenHost(kind: session.terminal), let capture = nativeWindowCaptures[host] { return capture }
        guard let binding = nativeBridgeBinding(session, requireWindowIdentity: true) else { return nil }
        if let existing = bridgeWindowCaptures[session.id], existing.binding == binding { return existing.capture }
        bridgeWindowCaptures.removeValue(forKey: session.id)?.capture.invalidate()
        let id = session.id
        let capture = TerminalWindowCapture(host: .orca, ownerBundleID: binding.ownerBundleID, requiresAccessibilityForMetadata: true,
            permissions: { TerminalWindowPermissions(screen: TerminalWindowCapture.screenPermissionGranted, keyboard: TerminalKeyboard.isAvailable, automation: true) },
            metadata: { [weak self] tty in
                guard let self else { return nil }
                return try await self.nativeBridgeWindowMetadata(sessionID: id, tty: tty, binding: binding)
            })
        bridgeWindowCaptures[id] = (binding, capture)
        return capture
    }
    private func nativeBridgeWindowMetadata(sessionID: String, tty: String, binding: NativeBridgeBinding) async throws -> TerminalWindowMetadata? {
        guard let session = sessions[sessionID], session.tty == tty, nativeBridgeBinding(session, requireWindowIdentity: true) == binding, binding.selected else { return nil }
        let token = nativeBridgeGeneration(binding)
        let metadata = try await Task.detached {
            try VSCodeWindowAdapter.metadata(ownerPID: binding.ownerPID, tty: tty, selected: binding.selected, bindingToken: token, terminalName: binding.terminalName, windowToken: binding.windowToken)
        }.value
        guard let current = sessions[sessionID], current.tty == tty, nativeBridgeBinding(current, requireWindowIdentity: true) == binding else { return nil }
        return metadata
    }

    public func connectRemoteTerminal(_ object: JSONObject) async throws -> RemoteTerminalFrame {
        guard !remoteInputStopped, let id = object["sessionID"] as? String, let session = sessions[id], session.phase != .ended,
              session.terminal != .pty else { throw RemoteHTTPError(409, "연결할 원래 CLI 세션을 찾지 못했습니다.") }
        if session.terminal == .vscode, nativeBridgeBinding(session) == nil,
           remoteObservedScreens[id].map({ Date().timeIntervalSince($0.observedAt) < 10 }) != true {
            throw RemoteHTTPError(409, "원래 편집기 세션의 식별자를 확인하지 못했습니다. Bridge를 업데이트하고 Mac에서 원래 터미널을 선택해주세요.")
        }
        let identity = nativeIdentity(session)
        guard try await Task.detached(operation: identity).value else { throw RemoteHTTPError(409, "원래 CLI의 PID 또는 TTY가 바뀌었습니다. 목록을 새로고침해주세요.") }
        let renderWindow = object["view"] as? String == "screen"
        if renderWindow, let capture = nativeWindowCapture(for: session) { capture.requestPermissions() }
        if let host = ScreenHost(kind: session.terminal), host != .pty { await connectScreenHost(host) }
        guard let current = sessions[id], current.pid == session.pid, current.started == session.started,
              current.tty == session.tty, current.terminal == session.terminal,
              current.bridgeID == session.bridgeID, current.terminalID == session.terminalID,
              try await Task.detached(operation: identity).value else { throw RemoteHTTPError(409, "권한을 확인하는 동안 원래 CLI가 바뀌었습니다. 다시 선택해주세요.") }
        if let binding = nativeBridgeBinding(current) { try await revealNativeBridge(binding, renderWindow: renderWindow) }
        else if let host = ScreenHost(kind: current.terminal), let adapter = screenAdapters[host] {
            let target = ScreenTarget(tty: current.tty, handle: current.screenHandle), show = adapter.reveal
            _ = try await Task.detached { try show(target) }.value
        } else { _ = try await reveal(current) }
        guard let revealed = sessions[id], revealed.phase != .ended,
              revealed.pid == session.pid, revealed.started == session.started, revealed.tty == session.tty,
              revealed.terminal == session.terminal, revealed.orcaHandle == session.orcaHandle,
              revealed.tmuxHandle == session.tmuxHandle,
              revealed.bridgeID == session.bridgeID, revealed.terminalID == session.terminalID,
              try await Task.detached(operation: identity).value else { throw RemoteHTTPError(409, "원래 CLI가 종료되거나 바뀌었습니다. 목록을 새로고침해주세요.") }
        if renderWindow { nativeWindowCapture(for: revealed)?.invalidate() }
        invalidateRemoteRead(id)
        return try await remoteTerminal(sessionID: id, realtime: true, renderWindow: renderWindow)
    }
    private func revealNativeBridge(_ binding: NativeBridgeBinding, renderWindow: Bool = false) async throws {
        guard let peer = peers[binding.peerID] else { throw RemoteHTTPError(409, "원래 편집기 창 연결이 끊겼습니다.") }
        let actionID = UUID().uuidString
        let generation: String? = try await withCheckedThrowingContinuation { continuation in
            remoteRevealReplies[actionID] = (binding.peerID, binding.terminalID, continuation)
            var message: JSONObject = ["method": "reveal", "native": true, "terminalID": binding.terminalID, "id": actionID,
                "generation": binding.generation, "expiresAt": Date().addingTimeInterval(5).timeIntervalSince1970 * 1000]
            if renderWindow { message["view"] = "screen" }
            guard peer.send(message) else {
                remoteRevealReplies.removeValue(forKey: actionID)?.continuation.resume(throwing: RemoteHTTPError(409, "원래 편집기 창 연결이 끊겼습니다.")); return
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self?.remoteRevealReplies.removeValue(forKey: actionID)?.continuation.resume(throwing: RemoteHTTPError(409, "원래 편집기 터미널을 표시했는지 확인하지 못했습니다. Mac에서 같은 창과 터미널을 선택해주세요."))
            }
        }
        guard let generation, let current = bridges[binding.peerID]?.first(where: { $0["id"] as? String == binding.terminalID }),
              current["nativeGeneration"] as? String == generation, current["selected"] as? Bool == true,
              !renderWindow || (current["nativeWindowVersion"] as? Int ?? 0) >= 2,
              !renderWindow || bridges[binding.peerID]?.filter({ $0["name"] as? String == binding.terminalName }).count == 1,
              current["ownerPID"] as? Int == Int(binding.ownerPID), current["windowToken"] as? String == binding.windowToken,
              current["name"] as? String == binding.terminalName,
              bridgeOwnerBundle(binding.ownerPID) == binding.ownerBundleID else {
            throw RemoteHTTPError(409, "원래 편집기 창과 터미널의 선택을 확인하지 못했습니다. Mac에서 같은 터미널을 선택해주세요.")
        }
    }

    public func remoteTerminal(sessionID: String, realtime: Bool = false, renderWindow: Bool = false,
                               initial: Bool = false, textOnly: Bool = false, requireFresh: Bool = false, reuseCompletedText: Bool = true) async throws -> RemoteTerminalFrame {
        let frameStart = RemoteTerminalPerformance.now; var frameSucceeded = false
        defer { RemoteTerminalPerformance.shared.observe(initial ? .firstFrame : .liveFrame,
            elapsed:RemoteTerminalPerformance.now-frameStart,succeeded:frameSucceeded) }
        guard let session = sessions[sessionID], session.phase != .ended else { throw RemoteHTTPError(409, "화면 연결이 없습니다. Mac의 연결 설정을 확인해주세요.") }
        let sourceCapture = [.terminal, .iterm].contains(session.terminal) ? nativeWindowCapture(for: session) : nil
        let capture = renderWindow ? sourceCapture ?? nativeWindowCapture(for: session) : nil
        let orcaMode = usesOrcaSnapshot(session)
        guard remoteCanRead(session) || sourceCapture != nil || capture != nil || orcaMode else { throw RemoteHTTPError(409, "화면 연결이 없습니다. Mac의 연결 설정을 확인해주세요.") }
        let hasFreshVT = remoteObservedScreens[sessionID].map { Date().timeIntervalSince($0.observedAt) < 10 } == true
        let nativeBinding = nativeBridgeBinding(session)
        let nativeOnly = session.terminal == .vscode && !hasFreshVT && nativeBinding != nil
        var nativeDisplay: TerminalNativeDisplay?
        if let capture {
            if let binding = session.terminal == .vscode ? nativeBinding : nil, !binding.selected {
                nativeDisplay = TerminalNativeDisplay(state: .inactive, message: "Mac에서 원래 편집기 창과 터미널을 선택하거나 연결 버튼으로 같은 터미널을 표시해주세요.")
            } else if remoteCanRead(session) || verifiedWindowCaptures[sessionID] != nil {
                do {
                    nativeDisplay = try await capture.read(TerminalCaptureTarget(pid: session.pid, started: session.started, tty: session.tty, agent: session.agent), validateIdentity: nativeIdentity(session))
                } catch {
                    try Task.checkCancellation()
                    let identity = nativeIdentity(session)
                    guard try await Task.detached(operation: identity).value else {
                        throw RemoteHTTPError(409, "원래 CLI의 PID 또는 TTY가 바뀌었습니다. 목록을 새로고침해주세요.")
                    }
                    nativeDisplay = TerminalNativeDisplay(state: .unavailable,
                        message: "원래 창 미리보기를 읽지 못했습니다. " + String(error.localizedDescription.prefix(1000)))
                }
            } else {
                nativeDisplay = capture.permissionState() ?? TerminalNativeDisplay(state: .unavailable, message: "연결 버튼을 눌러 Mac의 원래 터미널 화면을 연결해주세요.")
            }
        } else if renderWindow {
            nativeDisplay = TerminalNativeDisplay(state: .unavailable, message: "선택한 원본 터미널의 정확한 앱 창을 확인하지 못했습니다. 일반 터미널의 출력과 입력은 계속 사용할 수 있습니다.")
        } else { nativeDisplay = nil }
        // Permissions can change while a native capture is pending. Preflight
        // again before the legacy Apple-event path, without requesting consent.
        var automationBlocked = false
        if [.terminal,.iterm].contains(session.terminal), let sourceCapture {
            let permissionStart = RemoteTerminalPerformance.now; var permissionSucceeded = false
            defer { RemoteTerminalPerformance.shared.observe(.automation,elapsed:RemoteTerminalPerformance.now-permissionStart,succeeded:permissionSucceeded) }
            automationBlocked = try await !sourceCapture.checkAutomationPermission()
            permissionSucceeded = true
            guard !remoteInputStopped, let current = sessions[sessionID], current.phase != .ended,
                  current.pid == session.pid, current.started == session.started, current.tty == session.tty,
                  current.terminal == session.terminal, nativeWindowCapture(for:current) === sourceCapture else {
                throw RemoteHTTPError(409,"원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.")
            }
        }
        if automationBlocked {
            if renderWindow { nativeDisplay = capture?.permissionState() ?? TerminalNativeDisplay(state: .permissionRequired, message: "Mac에서 원래 터미널의 자동화 권한을 허용한 뒤 연결해주세요.") }
        }
        let raw: String, generation: String, observedAt: Date, appearance: TerminalAppearance?, cursor: TerminalCursor?
        var orcaBinding: RemoteOrcaBinding?, sourceReason: String?, outputReason: String?, display: TerminalTextSnapshot?
        if orcaMode {
            let observed: RemoteObservedScreen?
            if !remoteCanRead(session) {
                sourceReason = "연결 버튼을 눌러 Mac의 원래 Orca 터미널 화면을 연결해주세요. 새 터미널은 만들지 않습니다."
                observed = nil
            } else {
                do { observed = try await readOrcaScreen(session, realtime: realtime) }
                catch let error as RemoteHTTPError where error.status == 409 { throw error }
                catch {
                    try Task.checkCancellation()
                    sourceReason = "Orca 원본 ANSI 화면이 연결되지 않았습니다. " + String(error.localizedDescription.prefix(1000))
                    observed = nil
                }
            }
            if let observed {
                raw = observed.raw; generation = observed.generation; observedAt = observed.observedAt
                appearance = observed.appearance; cursor = observed.cursor; orcaBinding = observed.orcaBinding
            } else {
                raw = ""; generation = remoteGeneration(session, host: .orca) + ":ansi:unavailable"; observedAt = Date()
                appearance = nil; cursor = nil
                outputReason = sourceReason
                if renderWindow { nativeDisplay = TerminalNativeDisplay(state: .unavailable, message: sourceReason) }
            }
        } else if automationBlocked, let host = ScreenHost(kind: session.terminal) {
            raw = ""; generation = remoteGeneration(session, host: host) + ":automation-required"; observedAt = Date(); appearance = nil; cursor = nil
            sourceReason = "Mac에서 원래 터미널의 자동화 권한을 허용한 뒤 연결해주세요. 읽기 요청은 권한을 요청하지 않습니다."
            outputReason = sourceReason
        } else if nativeOnly, let binding = nativeBinding {
            raw = ""; generation = nativeBridgeGeneration(binding); observedAt = Date(); appearance = nil; cursor = nil
            outputReason = "Bridge가 연결되기 전의 기존 터미널 출력은 읽을 수 없습니다. 선택한 Mac 원본 터미널에 실시간 키 입력은 그대로 전달할 수 있습니다."
            if !binding.selected { sourceReason = "Mac에서 원래 편집기 창과 터미널을 선택하거나 연결 버튼으로 같은 터미널을 표시해주세요." }
        } else if !remoteCanRead(session), let host = ScreenHost(kind: session.terminal), sourceCapture != nil || nativeDisplay != nil {
            raw = ""; generation = remoteGeneration(session, host: host); observedAt = Date(); appearance = nil; cursor = nil
            outputReason = "연결 버튼을 눌러 원래 터미널의 출력과 입력을 연결해주세요. 새 터미널은 만들지 않습니다."
        } else if let host = ScreenHost(kind: session.terminal), let adapter = screenAdapters[host] {
            let observed = try await readRemoteScreen(session, host: host, adapter: adapter, realtime: realtime, initial: initial && !renderWindow, textOnly: textOnly, requireFresh: requireFresh, reuseCompletedText: reuseCompletedText)
            raw = observed.raw; generation = observed.generation; observedAt = observed.observedAt
            appearance = observed.appearance; cursor = observed.cursor
            display = observed.display
        } else {
            guard let observed = remoteObservedScreens[sessionID], Date().timeIntervalSince(observed.observedAt) < 10 else { throw RemoteHTTPError(409, "최신 터미널 화면을 받지 못했습니다. VS Code 연결을 확인해주세요.") }
            raw = observed.raw; generation = observed.generation; observedAt = observed.observedAt
            appearance = observed.appearance; cursor = observed.cursor
            display = observed.display
        }
        guard let current = sessions[sessionID], current.phase != .ended, current.tty == session.tty,
              current.pid == session.pid, current.started == session.started, current.terminal == session.terminal,
              current.orcaHandle == session.orcaHandle, current.bridgeID == session.bridgeID, current.terminalID == session.terminalID,
              current.tmuxHandle == session.tmuxHandle,
              !nativeOnly || nativeBridgeBinding(current) == nativeBinding,
              remoteCanRead(current) || sourceCapture != nil || capture != nil || usesOrcaSnapshot(current) else { throw RemoteHTTPError(409, "세션 연결이 바뀌었습니다. 목록을 새로고침해주세요.") }
        // Reading the same screen in another browser must not invalidate an input draft.
        // An actual screen/generation change or a consumed frame gets a new token.
        let previous = remoteFrames[sessionID]
        let presented = display?.screen ?? raw
        // A cached observation carries the same timestamp and immutable source
        // text. Reuse the prior projections without rescanning the full screen.
        let sameSourceText = ScreenTextEquality.identical(previous?.raw, raw)
        let sameObservation = display == nil && capture == nil && previous?.usesRawPresentation == true &&
            previous?.generation == generation && previous?.frame.observedAt == observedAt && sameSourceText
        // A repeated oversized frame already owns the exact truncated view.
        // Reusing it avoids walking and copying 160k graphemes on every browser
        // poll; native display text still takes the normal path because it may
        // change independently of the underlying terminal frame.
        let usesRawPresentation = display == nil
        let reusableScreen = usesRawPresentation && previous?.usesRawPresentation == true &&
            previous?.generation == generation && sameSourceText
        let screen: String
        if reusableScreen, let previous { screen = previous.frame.screen }
        else {
            // Byte/code-unit counts bound Character count without walking short
            // foreign strings by grapheme. Larger inputs keep the exact old suffix.
            let units = presented.isContiguousUTF8 ? presented.utf8.count : presented.utf16.count
            if units <= 160_000 {
                // Foundation bridge strings can traverse their NSString-backed
                // storage again on every JSON encode. The screen is already
                // captured as an immutable revision, so copy that text once to
                // native UTF-8 storage before retaining it in the frame cache.
                screen = presented.isContiguousUTF8 ? presented : String(decoding: presented.utf8, as: UTF8.self)
            } else { screen = String(presented.suffix(160_000)) }
        }
        let visibleAppearance = ScreenTextEquality.identical(screen, raw) ? appearance : nil
        let visibleCursor = ScreenTextEquality.identical(screen, presented) ? (display?.cursor ?? cursor)?.validated(for: screen) : nil
        let sameSource = sameObservation || sameSourceText && ScreenTextEquality.identical(previous?.frame.screen, screen)
        let token = sameSource && previous?.generation == generation && previous?.frame.appearance == visibleAppearance && previous?.frame.cursor == visibleCursor && previous?.frame.nativeDisplay == nativeDisplay && previous?.frame.outputReason == outputReason ? previous!.frame.revision : UUID().uuidString
        let inputIdentity = [.terminal, .tmux].contains(current.terminal) ? terminalInputIdentity(current.pid) : nil
        if let inputIdentity, inputIdentity.pid != current.pid || inputIdentity.processStart != current.started {
            throw RemoteHTTPError(409, "원래 CLI의 실행 식별자가 바뀌었습니다. 목록을 새로고침해주세요.")
        }
        // Presentation generations (for example Automation availability) may
        // rotate stream tokens, but must never replace the original lifetime.
        if let stream = remoteStreams[sessionID] {
            guard stream.identity == nil && inputIdentity == nil || stream.identity.map({ inputIdentity?.sameProcess(as: $0) == true }) == true else {
                throw RemoteHTTPError(409, "원래 CLI의 실행 시각이나 TTY가 바뀌었습니다. 입력하지 않았습니다.")
            }
        }
        if remoteStreams[sessionID]?.generation != generation {
            remoteStreams[sessionID] = (generation, UUID().uuidString, remoteStreams[sessionID]?.identity ?? inputIdentity)
        }
        let registration = current.bridgeID.flatMap { bridges[$0] }?.first { $0["id"] as? String == current.terminalID }
        let relaySupported = !automationBlocked && (!orcaMode || orcaBinding != nil) && (nativeOnly ? nativeBinding?.selected == true : current.terminal != .vscode || (registration?["remoteInputVersion"] as? Int ?? 0) >= 3)
        var keys = remoteCanRead(current) ? remoteKeys(current) : []
        if automationBlocked { keys = [] }
        else if orcaMode { keys = orcaBinding != nil ? remoteKeys(current) : [] }
        else if nativeOnly { keys = nativeBinding?.selected == true ? ["characters", "enter", "escape", "interrupt", "up", "down", "left", "right", "backspace", "delete", "home", "end", "tab"] : [] }
        var frame = RemoteTerminalFrame(sessionID: sessionID, screen: screen, revision: token,
            observedAt: observedAt, keys: keys, inputReason: sourceReason ?? remoteInputReason(current), appearance: visibleAppearance,
            cursor: visibleCursor, streamID: relaySupported ? remoteStreams[sessionID]?.token : nil, nativeDisplay: nativeDisplay, outputReason: outputReason, sequence: remoteFrameSequence)
        // The last frame already retains this raw screen. Reuse only immutable
        // detection, including a negative result; replies and input checks stay live.
        frame.question = previous?.agent == current.agent && sameSourceText
            ? previous?.frame.question : TerminalChoiceQuestion.detect(raw, agent: current.agent)
        if textOnly, current.terminal == .terminal, inputIdentity != nil, frame.inputReason == nil,
           screenAdapters[.terminal]?.backgroundInput != nil, let question = frame.question,
           question.backgroundSelection(for: question.command(for: question.selected)) != nil, !frame.keys.contains("choice") {
            frame.keys.append("choice")
        }
        if var question = frame.question {
            question.reply = savedReply("terminalChoice:\(sessionID):\(question.id)")
            frame.question = question
        }
        if let previous, previous.frame.revision == frame.revision,
           RemoteTerminalControls(previous.frame) == RemoteTerminalControls(frame) {
            frame.sequence = previous.frame.sequence
        } else {
            remoteFrameSequence += 1
            frame.sequence = remoteFrameSequence
        }
        remoteFrames[sessionID] = (frame, raw, generation, usesRawPresentation, orcaBinding, nativeOnly ? nativeBinding : nil, current.agent)
        frameSucceeded = true
        return frame
    }

    /// Scrollback never enters screen analysis, approval receipts or input revisions.
    public func remoteTerminalHistory(sessionID:String,snapshot:String?=nil,page:Int?=nil,refresh:Bool=false) async throws -> TerminalHistoryPage {
        guard !remoteInputStopped,let session=sessions[sessionID],session.phase != .ended,session.terminal == .terminal,
              remoteCanRead(session),let adapter=screenAdapters[.terminal],let history=adapter.history else {
            throw RemoteHTTPError(409,"이 세션의 전체 기록을 읽을 수 없습니다. Mac 기본 Terminal 연결을 확인해주세요.")
        }
        if let capture=nativeWindowCapture(for:session),try await !capture.checkAutomationPermission() {throw TerminalAdapterError.permissionDenied}
        let reader=singleProcessReader,pid=session.pid,started=session.started,tty=session.tty,agent=session.agent
        let verify:@Sendable () throws -> Bool = {try reader(pid).contains {$0.pid==pid && $0.started==started && "/dev/"+$0.tty==tty && $0.agent==agent}}
        guard try await Task.detached(operation:verify).value else {throw RemoteHTTPError(409,"원래 CLI의 실행 정보가 바뀌었습니다. 목록을 새로고침해주세요.")}
        let target=ScreenTarget(tty:tty,sourcePID:pid,sourceStarted:started)
        let source=sessionID+"\n"+String(pid)+"\n"+started+"\n"+tty+"\n"+session.channel.rawValue
        if terminalHistoryStore==nil {terminalHistoryStore=TerminalHistoryStore(directory:paths.directory.appendingPathComponent("terminal-history-cache",isDirectory:true))}
        let result=try await terminalHistoryStore!.page(sessionID:sessionID,source:source,snapshot:snapshot,page:page,refresh:refresh,capture:{
            guard try verify() else {throw RemoteHTTPError(409,"원래 CLI가 바뀌어 기록을 읽지 않았습니다.")}
            let text=try await adapter.isolatedRead(.terminal) { try history(target) }
            guard try verify() else {throw RemoteHTTPError(409,"기록을 읽는 동안 원래 CLI가 바뀌었습니다.")}
            return text
        })
        guard !remoteInputStopped,let current=sessions[sessionID],current.phase != .ended,current.pid==pid,current.started==started,
              current.tty==tty,current.channel==session.channel,remoteCanRead(current) else {throw RemoteHTTPError(409,"기록을 읽는 동안 세션 연결이 바뀌었습니다.")}
        return result
    }

    public func remoteInput(_ object: JSONObject) async throws -> JSONObject {
        if let id=object["sessionID"] as? String {cancelCodexProgressCheck(id)}
        if let id = object["sessionID"] as? String, let pending = terminalChoiceTasks[id] {
            manuallyChangedTerminalChoices[id] = pending.generation + ":" + pending.questionID
            cancelTerminalChoice(id)
        }
        return try await remoteInput(object, automaticAuthorization: nil)
    }

    func remoteInput(_ object: JSONObject, automaticAuthorization: (@MainActor () throws -> Void)?, authorizationSource: String = "현재 모델 자동 유지", codexStatusQuery: Bool = false, backgroundOnly: Bool = false, callerConfirmsCommand: Bool = false, memberInterrupt: GroupMemberInterrupt.Action? = nil, claudeSetting: LiveSessionSetting? = nil) async throws -> JSONObject {
        var deliveryStarted = false
        do { return try await performRemoteInput(object, deliveryStarted: &deliveryStarted, automaticAuthorization: automaticAuthorization, authorizationSource: authorizationSource, codexStatusQuery: codexStatusQuery, backgroundOnly: backgroundOnly, callerConfirmsCommand: callerConfirmsCommand, memberInterrupt: memberInterrupt, claudeSetting: claudeSetting) }
        catch {
            var diagnostics = (error as? RemoteHTTPError)?.diagnostics ?? [:]
            if diagnostics["delivery"] == nil { diagnostics["delivery"] = deliveryStarted ? "unknown" : "not_started" }
            throw RemoteHTTPError((error as? RemoteHTTPError)?.status ?? 409, error.localizedDescription, diagnostics: diagnostics)
        }
    }

    private func performRemoteInput(_ object: JSONObject, deliveryStarted: inout Bool, automaticAuthorization: (@MainActor () throws -> Void)?, authorizationSource: String, codexStatusQuery: Bool, backgroundOnly: Bool, callerConfirmsCommand: Bool, memberInterrupt: GroupMemberInterrupt.Action?, claudeSetting: LiveSessionSetting?) async throws -> JSONObject {
        try automaticAuthorization?()
        let relay = object["relay"] as? Bool == true
        guard !remoteInputStopped, let id = object["sessionID"] as? String, let token = object["revision"] as? String,
              let kind = (object["kind"] as? String).flatMap(RemoteTerminalInput.Kind.init(rawValue:)),
              let session = sessions[id], session.phase != .ended,
              let observed = remoteFrames[id], relay || observed.frame.revision == token,
              Date().timeIntervalSince(observed.frame.observedAt) < 10 else { throw RemoteHTTPError(409, "화면이 오래되었거나 연결이 바뀌었습니다. 최신 화면을 확인하고 다시 입력해주세요.") }
        if relay {
            guard ![.text, .submit].contains(kind), let stream = object["streamID"] as? String,
                  observed.frame.streamID == stream, remoteStreams[id]?.token == stream,
                  remoteStreams[id]?.generation == observed.generation else { throw RemoteHTTPError(409, "터미널 연결이 바뀌었습니다. 최신 화면을 확인해주세요.") }
            if let host = ScreenHost(kind: session.terminal), observed.generation != remoteGeneration(session, host: host) {
                let orcaGeneration = observed.orcaBinding.map { remoteGeneration(session, host: .orca) + ":ansi:" + $0.token }
                guard host == .orca, observed.generation == orcaGeneration else {
                    throw RemoteHTTPError(409, "대상 터미널이 바뀌었습니다. 최신 화면을 확인해주세요.")
                }
            }
        }
        let orcaInput = usesOrcaSnapshot(session)
        var orcaOwnerPID: Int32?
        if orcaInput {
            guard relay, ![.text, .submit].contains(kind), observed.orcaBinding != nil else {
                throw RemoteHTTPError(409, "Orca 원본 ANSI 화면의 실시간 연결을 확인하고 다시 입력해주세요.")
            }
        }
        let nativeBinding = session.terminal == .vscode ? nativeBridgeBinding(session) : nil
        let nativeInput = observed.nativeBinding != nil
        if nativeInput {
            guard relay, ![.text, .submit].contains(kind), nativeBinding == observed.nativeBinding,
                  nativeBinding?.selected == true, observed.generation == nativeBinding.map(nativeBridgeGeneration) else {
                throw RemoteHTTPError(409, "원래 편집기 터미널의 실시간 연결을 확인하고 다시 입력해주세요.")
            }
        }
        if let reason = remoteInputReason(session) { throw RemoteHTTPError(409, reason) }
        // Only a private status query can navigate. An authorized leader can
        // request Escape alone, with the same exact-tab and live-screen checks.
        let navigating = codexStatusQuery && groupStatusQueries.contains(id) && sendingMessages.contains(id) &&
            (kind == .left || kind == .escape)
        let dismissing = memberInterrupt == .dismissStatus && groupWorkerActions.contains(id) && kind == .escape
        let statusModalKey = (navigating || dismissing) && backgroundOnly && automaticAuthorization != nil &&
            session.terminal == .terminal && session.agent == .codex && !relay &&
            observed.frame.keys.contains("submit") && observed.frame.question == nil && CodexStatusIdentity.modalPage(observed.raw) != nil
        if let memberInterrupt {
            guard !codexStatusQuery, backgroundOnly, automaticAuthorization != nil, groupWorkerActions.contains(id),
                  kind == .escape, !relay || orcaInput,
                  memberInterrupt == .dismissStatus ? statusModalKey : GroupMemberInterrupt.ready(observed.raw, agent: session.agent) else {
                throw RemoteHTTPError(409, "원래 탭의 중단 안내를 다시 확인해주세요.")
            }
        }
        let tabEscape = memberInterrupt == .interrupt && session.terminal == .terminal && session.agent == .codex &&
            observed.frame.keys.contains("submit") && screenAdapters[.terminal]?.backgroundInterruptInput != nil
        guard !restartingTerminal(id), !remoteInputSessions.contains(id), statusModalKey || tabEscape ||
              (kind == .eraseLine ? automaticAuthorization != nil && backgroundOnly && observed.frame.keys.contains("backspace") : observed.frame.keys.contains(kind.rawValue)) else { throw RemoteHTTPError(409, "다른 입력이 진행 중이거나 지원하지 않는 키입니다. 화면을 확인해주세요.") }
        if !relay && automaticInputBusy(id) { throw RemoteHTTPError(409, "Mac에서 승인 또는 이어서 진행 입력을 전달하고 있습니다. 잠시 뒤 화면을 확인해주세요.") }
        var request = RemoteTerminalInput(kind: kind, text: object["text"] as? String ?? "", relay: relay)
        try request.validate()
        if let claudeSetting {
            guard session.agent == .claude, automaticAuthorization != nil, callerConfirmsCommand,
                  backgroundOnly, !relay, sendingMessages.contains(id),
                  claudeSetting.accepts(request, screen: observed.raw) else {
                throw RemoteHTTPError(409, "Claude Code 설정을 적용할 화면이 바뀌었습니다.")
            }
            request.claudeSetting = claudeSetting
        }
        let input = request
        // This capability is private; callers cannot enable it through JSON. It
        // permits only the read-only slash command in a visibly empty Codex composer.
        if codexStatusQuery && !statusModalKey {
            guard [.message, .submit].contains(kind), ["/status", "/pwd"].contains(input.text),
                  codexGroupStatusEligible(session), CodexStatusIdentity.canQuery(observed.raw) else {
                throw RemoteHTTPError(409, "Codex 입력 상태가 바뀌어 세션 ID 조회를 보류했습니다.")
            }
        }
        if kind == .message {
            guard relay, codexStatusQuery || !session.pendingInTerminal, session.phase != .approval, !RemoteMessageReadiness.hasMenu(observed.raw, agent: session.agent),
                  [.terminal, .tmux].contains(session.terminal) else {
                throw RemoteHTTPError(409, "현재 원본 터미널의 질문에 먼저 답변해주세요.")
            }
        }
        if kind == .choice {
            let delegated = delegatedPermissionInputs.contains(id)
            guard let currentQuestion = delegated ? TerminalChoiceQuestion.detectPermission(observed.raw, agent: session.agent)
                                                  : TerminalChoiceQuestion.detect(observed.raw, agent: session.agent),
                  let questionID = object["questionID"] as? String, questionID == currentQuestion.id,
                  replyingQuestions.contains("terminalChoice:\(id):\(questionID)"),
                  let target = currentQuestion.targetIndex(command: input.text), currentQuestion.options.indices.contains(target),
                  currentQuestion.command(for: target) == input.text else {
                throw RemoteHTTPError(409, "질문이나 선택지가 바뀌어 답변하지 않았습니다. 현재 질문을 확인해주세요.")
            }
        }
        remoteInputSessions.insert(id)
        remoteTerminalChanges[id]?.notify()
        defer {
            remoteInputSessions.remove(id)
            // A background operation that never wrote must not block its focus-independent delivery.
            if !backgroundOnly || deliveryStarted { remoteInputUntil[id] = Date().addingTimeInterval(0.8) }
            invalidateRemoteRead(id)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 810_000_000)
                guard let self, !self.remoteInputStopped, !self.userInputHasPriority(id) else { return }
                self.scheduleSystemSafety(id); self.scheduleScreenApproval(id); self.scheduleCapacityResume(id)
            }
        }
        // Reserve user priority before awaiting an approval already being written.
        let deadline = Date().addingTimeInterval(10)
        while automaticInputBusy(id) {
            guard Date() < deadline else { throw RemoteHTTPError(409, "승인 입력이 끝나지 않았습니다. 화면을 확인한 뒤 다시 입력해주세요.") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if orcaInput {
            guard let snapshotReader = orcaSnapshotReader, let handle = session.orcaHandle, let binding = observed.orcaBinding else {
                throw RemoteHTTPError(409, "원래 Orca 터미널의 세대를 확인하지 못해 입력하지 않았습니다.")
            }
            do {
                let latest = try await snapshotReader(handle)
                try Self.validateOrcaSnapshot(latest)
                guard RemoteOrcaBinding(latest) == binding else { throw OrcaTerminalStreamError.unavailable("원래 PTY의 실행 세대가 바뀌었습니다.") }
                orcaOwnerPID = latest.ownerPID
            } catch {
                throw RemoteHTTPError(409, "원래 Orca 터미널을 다시 확인하지 못해 입력하지 않았습니다. " + String(error.localizedDescription.prefix(1000)))
            }
        }
        let reader = processReader
        let currentRecords: [ProcessRecord]
        if session.terminal == .tmux {
            guard let current = TmuxRelay.currentProcess(pid: session.pid, started: session.started, tty: session.tty, agent: session.agent) else {
                throw RemoteHTTPError(409, "원래 tmux CLI가 종료되거나 입력 대상이 바뀌었습니다. 목록을 새로고침해주세요.")
            }
            currentRecords = [current]
        } else if session.terminal == .terminal, input.isRelay, ![.message,.choice].contains(kind) {
            let single = singleProcessReader
            currentRecords = try await Task.detached { try single(session.pid) }.value
        } else { currentRecords = try await Task.detached { try reader() }.value }
        let tty = session.tty.replacingOccurrences(of: "/dev/", with: "")
        if let orcaOwnerPID, !currentRecords.contains(where: { $0.pid == orcaOwnerPID && $0.tty == tty }) {
            throw RemoteHTTPError(409, "데몬의 원래 PTY 소유 프로세스가 선택한 CLI의 TTY와 달라 입력하지 않았습니다.")
        }
        guard let process = currentRecords.first(where: { $0.pid == session.pid && $0.started == session.started && $0.tty == tty && $0.agent == session.agent }),
              !remoteInputStopped, process.isForeground, let current = sessions[id], current.phase != .ended, remoteInputReason(current) == nil,
              current.pid == session.pid, current.started == session.started, current.tty == session.tty,
              current.terminal == session.terminal, current.orcaHandle == session.orcaHandle,
              current.tmuxHandle == session.tmuxHandle,
              current.bridgeID == session.bridgeID, current.terminalID == session.terminalID,
              !nativeInput || nativeBridgeBinding(current) == nativeBinding,
              kind != .message || (codexStatusQuery ? codexGroupStatusEligible(current) : !current.pendingInTerminal && current.phase != .approval),
              !orcaInput || remoteOrcaBindings[id]?.binding == observed.orcaBinding && remoteFrames[id]?.orcaBinding == observed.orcaBinding,
              (relay ? remoteStreams[id]?.token == (object["streamID"] as? String) : remoteFrames[id]?.frame.revision == token) else { throw RemoteHTTPError(409, "대상 CLI나 화면 상태가 바뀌었습니다. 최신 화면을 확인해주세요.") }
        if session.terminal == .terminal, relay || ![.text, .submit, .enter].contains(kind) {
            guard let original = remoteStreams[id]?.identity, let source = terminalInputIdentity(session.pid),
                  source.sameProcess(as: original), source.foregroundGroup == source.processGroup else {
                throw RemoteHTTPError(409, "원래 CLI의 실행 시각, TTY 또는 입력 대상이 바뀌어 입력하지 않았습니다.")
            }
        }
        // Pause, opt-out and a replaced model question can cancel during the
        // asynchronous process check. Web callers cannot supply this callback.
        if memberInterrupt != nil, await nativeUserInputHasPriority(id, backgroundOnly: true) {
            throw RemoteHTTPError(409, "대상 탭의 사용자 입력을 보호하기 위해 중단하지 않았습니다.")
        }
        try automaticAuthorization?()
        if codexStatusQuery {
            guard !(await nativeUserInputHasPriority(id,backgroundOnly:backgroundOnly)), !snapshot.paused, !automaticInputBusy(id),
                  codexGroupStatusEligible(current) else {
                throw RemoteHTTPError(409, "Codex 입력 상태가 바뀌어 세션 ID 조회를 보류했습니다.")
            }
        }
        let command = !callerConfirmsCommand && !codexStatusQuery && [.message, .submit].contains(kind)
            ? TerminalSlashCommand(input.text, session: current, before: observed.raw) : nil
        if command != nil, !Self.emptyGroupComposer(observed.raw, agent: current.agent) || RemoteMessageReadiness.hasMenu(observed.raw, agent: current.agent) {
            throw RemoteHTTPError(409, "슬래시 명령을 보낼 빈 입력창을 확인하지 못했습니다.", diagnostics: ["delivery": "not_started"])
        }
        let previousThread = await slashConversationID(command, session: current)
        let history = await slashHistory(command, session: current)
        // Reserve this exact frame before writing. Neither a timeout nor a second click replays it.
        if !relay { remoteFrames.removeValue(forKey: id) }
        invalidateRemoteRead(id)
        let textual = [.text, .submit, .message, .characters].contains(kind)
        var event = AuditEvent(sessionID: id, summary: textual ? String(input.text.prefix(200)) : kind.rawValue,
            outcome: "웹 입력 전달 확인 중", source: "같은 네트워크 웹", context: AuditContext(session: session), request: kind.rawValue, answer: textual ? input.text : kind.rawValue)
        if automaticAuthorization != nil { event.source = authorizationSource }
        if codexStatusQuery { event.source = "Codex 세션 ID 조회" }
        if kind == .choice, let question = TerminalChoiceQuestion.detect(observed.raw, agent: session.agent), let selected = question.targetIndex(command: input.text) {
            event.summary = question.question; event.request = question.question + "\n" + question.options.joined(separator: "\n"); event.answer = question.options[selected]
        }
        guard log(event) else { throw RemoteHTTPError(409, "입력 내역을 저장하지 못해 전송하지 않았습니다.") }
        do {
            deliveryStarted = true
            let sent: Bool
            var screenChanged = false
            if let host = ScreenHost(kind: session.terminal), let adapter = screenAdapters[host] {
                let job = currentRecords.filter { $0.tty == tty && $0.processGroup == process.processGroup }.map(\.pid)
                let target = ScreenTarget(tty: session.tty, handle: session.screenHandle, jobPIDs: job,
                    sourcePID: session.pid, sourceStarted: session.started, sourceIdentity: remoteStreams[id]?.identity)
                let write: @Sendable (ScreenTarget, String, AgentKind, RemoteTerminalInput) throws -> TerminalDelivery
                if memberInterrupt == .interrupt, host == .terminal, let interrupt = adapter.backgroundInterruptInput {
                    write = interrupt
                } else if statusModalKey {
                    guard let navigate = adapter.backgroundStatusInput else {
                        throw RemoteHTTPError(409, "상태 창을 확인할 수 없습니다.", diagnostics: ["delivery": "not_started"])
                    }
                    write = navigate
                } else if backgroundOnly, host == .terminal {
                    guard let background = adapter.backgroundInput else {
                        throw RemoteHTTPError(409, "포커스 없는 터미널 전달을 사용할 수 없습니다.", diagnostics: ["delivery": "not_started"])
                    }
                    write = background
                } else { write = adapter.input }
                // Raw terminal adapters must send a paste event followed by
                // Enter. Codex can treat Enter in a burst of plain keys as
                // part of the paste and leave /status in the composer.
                let adapterInput = codexStatusQuery && kind == .submit && host != .terminal
                    ? RemoteTerminalInput(kind: .message, text: input.text)
                    : input
                let send: @Sendable () throws -> TerminalDelivery = { try write(target, observed.raw, session.agent, adapterInput) }
                let result: TerminalDelivery
                if host == .terminal && !statusModalKey && !tabEscape && ((!backgroundOnly && kind != .choice) || [.eraseLine, .escape].contains(kind)) {
                    result = try await adapter.dispatchKeyboardInput(host, send)
                } else {
                    result = try await adapter.dispatchInput(host, send)
                }
                sent = result == .sent
                screenChanged = result == .screenChanged
            } else if let peerID = session.bridgeID, let peer = peers[peerID], let terminalID = session.terminalID {
                let actionID = UUID().uuidString
                sent = try await withCheckedThrowingContinuation { continuation in
                    remoteInputReplies[actionID] = (peerID, continuation)
                    var message: JSONObject = ["method": "remoteInput", "id": actionID, "terminalID": terminalID,
                        "screen": observed.raw, "generation": nativeInput ? nativeBinding!.generation : String(observed.generation.dropFirst(peerID.count + 1)),
                        "kind": kind.rawValue, "text": input.text, "agent": session.agent.rawValue,
                        "relay": relay, "expiresAt": Date().addingTimeInterval(2).timeIntervalSince1970 * 1000]
                    if nativeInput { message["native"] = true }
                    guard peer.send(message) else {
                        remoteInputReplies.removeValue(forKey: actionID)?.continuation.resume(throwing: AppError.message("VS Code 연결이 끊겨 전달 결과를 확인하지 못했습니다.")); return
                    }
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        self?.remoteInputReplies.removeValue(forKey: actionID)?.continuation.resume(throwing: AppError.message("입력 전달 결과를 확인하지 못했습니다. 입력을 다시 보내지 말고 화면을 확인해주세요."))
                    }
                }
            } else { sent = false }
            invalidateRemoteRead(id)
            guard sent else {
                event.outcome = "웹 입력 미전달 · 화면 변경"; _ = log(event)
                var diagnostics = ["delivery": "not_started", "retryable": "true"]
                if screenChanged { diagnostics["reason"] = "screen_changed" }
                throw RemoteHTTPError(409, "현재 화면이나 CLI가 바뀌어 입력하지 않았습니다. 최신 화면을 확인해주세요.", diagnostics: diagnostics)
            }
            if let command {
                try await confirmSlashCommand(command, original: current, stream: observed.frame.streamID, previousThread: previousThread, history: history)
                event.outcome = "CLI 명령 실행 확인"; _ = log(event)
                return ["sent": true, "execution": "confirmed", "message": "원래 CLI에서 명령 실행을 확인했습니다."]
            }
            event.outcome = "웹 입력 전달"; _ = log(event)
            return ["sent": true, "message": "터미널에 입력을 전달했습니다. 화면에서 반영 결과를 확인하세요."]
        } catch let error as RemoteHTTPError where error.diagnostics?["delivery"] == "not_started" {
            deliveryStarted = false
            if event.outcome == "웹 입력 전달 확인 중" {
                event.outcome = "웹 입력 미전달 · " + error.message
                _ = log(event)
            }
            throw error
        } catch let deferred as AutomationIPC.InputNotStarted {
            deliveryStarted = false
            event.outcome = "웹 입력 미전달 · 터미널 연결 대기"
            _ = log(event)
            throw RemoteHTTPError(409,deferred.localizedDescription,diagnostics:["delivery":"not_started","retryable":"true"])
        } catch {
            if event.outcome == "웹 입력 전달 확인 중" {
                event.outcome = (error as? RemoteHTTPError)?.diagnostics?["execution"] == "rejected" ? "CLI 명령 거절" : "웹 입력 결과 미확인"
                _ = log(event)
            }
            throw error
        }
    }

    func restartingTerminal(_ id: String) -> Bool {
        sessions[id].map { restartTerminalOwners[$0.tty] != nil } ?? false
    }

    func automaticInputBusy(_ id: String) -> Bool {
        restartingTerminal(id) || activeAutomaticInput(id)
    }

    func restartInputInFlight(on tty: String) -> Bool {
        sessions.values.contains { session in
            let id = session.id
            return session.tty == tty && (sendingMessages.contains(id) || remoteInputSessions.contains(id) ||
                groupStatusQueries.contains(id) || changingGoals.contains(id) || activeAutomaticInput(id))
        }
    }

    private func activeAutomaticInput(_ id: String) -> Bool {
        automaticInputSessions.contains(id) || osPermissionActing != nil || systemSafetyTasks[id] != nil || capacityStates[id]?.phase == .sending || pendingActions.values.contains { $0.sessionID == id }
    }

    static func beforeTerminalWrite(_ error: Error) -> RemoteHTTPError {
        let http = error as? RemoteHTTPError
        var diagnostics = http?.diagnostics ?? [:]
        diagnostics["delivery"] = "not_started"
        if TerminalAppleEvents.isTransientReadFailure(error) || error is AutomationIPC.ReadNotStarted || error is AutomationIPC.Failure || http?.status == 503 {
            diagnostics["retryable"] = "true"
        }
        return RemoteHTTPError(http?.status ?? 409, error.localizedDescription, diagnostics:diagnostics)
    }

    private func slashConversationID(_ command: TerminalSlashCommand?, session: AgentSession) async -> UUID? {
        guard let command, ["clear", "new"].contains(command.name),
              let row = try? await readSessionGroupSessions(runtimeID: session.id, reconcile: false, useStatusCache: false).first,
              !row.providerIdentityAmbiguous else { return nil }
        return row.conversationID.flatMap(UUID.init(uuidString:))
    }

    private func slashHistory(_ command: TerminalSlashCommand?, session: AgentSession) async -> CodexStatusIdentity? {
        guard command?.name == "status" else { return nil }
        return try? await groupStatusHistory(session) { CodexStatusIdentity(screen: $0) }
    }

    /// A write receipt cannot establish that the CLI dispatched a command. Poll only this
    /// process, with a bounded number of fresh reads; never replay the command body.
    private func confirmSlashCommand(_ command: TerminalSlashCommand, original: AgentSession, stream: String?, previousThread: UUID?, history: CodexStatusIdentity? = nil) async throws {
        var checkedReturn = false
        let reader = singleProcessReader
        let end = ProcessInfo.processInfo.systemUptime + 5
        for attempt in 0..<10 {
            try Task.checkCancellation()
            guard !remoteInputStopped, ProcessInfo.processInfo.systemUptime < end else { break }
            try await Task.sleep(for: .milliseconds(attempt < 3 ? 180 : 450))
            if ["exit", "quit"].contains(command.name),
               let records = try? await Task.detached(priority: .utility, operation: { try reader(original.pid) }).value,
               !records.contains(where: { $0.key == original.id }) { return }
            guard let current = sessions[original.id], current.pid == original.pid, current.started == original.started,
                  current.tty == original.tty, current.agent == original.agent, current.phase != .ended else { break }
            if let previousThread, [0, 3, 7, 9].contains(attempt),
               let next = await slashConversationID(command, session: current), next != previousThread { return }
            guard let frame = try? await remoteTerminal(sessionID: current.id, realtime: true, textOnly: true, requireFresh: true),
                  frame.outputReason == nil, stream == nil || stream == frame.streamID else { continue }
            if let history, [2, 7, 9].contains(attempt),
               let cards = try? await groupStatusHistory(current, project: { CodexStatusIdentity.cards($0) }),
               history.freshThread(in: cards) != nil { return }
            switch command.result(in: frame.screen) {
            case .confirmed:
                if history == nil || history?.freshThread(in: CodexStatusIdentity.cards(frame.screen)) != nil { return }
            case .rejected:
                throw RemoteHTTPError(422, "원래 CLI가 명령을 인식하지 못했습니다.", diagnostics: ["delivery": "submitted", "execution": "rejected"])
            case .pending: break
            }
            // Only a complete draft matching the pre-write transcript and footer owns
            // this Return. A menu, edited draft, changed process or recent user key wins.
            if !checkedReturn, attempt >= 2, command.ownsDraft(frame.screen),
               !snapshot.paused, !current.pendingInTerminal, !automaticInputBusy(current.id),
               let host = ScreenHost(kind: current.terminal), [.terminal, .iterm].contains(host),
               let adapter = screenAdapters[host],
               !(await nativeUserInputHasPriority(current.id, backgroundOnly: true)),
               let identity = terminalInputIdentity(current.pid), identity.processStart == current.started,
               identity.foregroundGroup == identity.processGroup {
                let target = ScreenTarget(tty: current.tty, handle: current.screenHandle, jobPIDs: [current.pid],
                    sourcePID: current.pid, sourceStarted: current.started, sourceIdentity: identity)
                let write = host == .terminal ? adapter.backgroundInput : adapter.input
                checkedReturn = true
                if let write {
                    _ = try? await adapter.dispatchInput(host) { try write(target, frame.screen, current.agent, .init(kind: .enter)) }
                }
            }
        }
        throw RemoteHTTPError(409, "명령을 입력했지만 원래 CLI의 실행 결과를 확인하지 못했습니다. 명령을 다시 보내지 않았습니다.",
                              diagnostics: ["delivery": "unknown", "execution": "unconfirmed"])
    }

    func sendOriginalTerminalMessage(_ original: AgentSession, object: JSONObject,
                                            codexStatusQuery: Bool = false, textOnly: Bool = false, backgroundOnly: Bool = false,
                                            callerConfirmsCommand: Bool = false, questionAuthorization: (@MainActor () throws -> Void)? = nil,
                                            preflight: ((RemoteTerminalFrame) async throws -> Void)? = nil) async throws -> JSONObject {
        var outcome = "not_started"
        do {
            guard original.agent != .shell, let text = object["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("\0"),
                  let suppliedRevision = object["revision"] as? String, !suppliedRevision.isEmpty else {
                throw RemoteHTTPError(400, "메시지와 원본 터미널 연결을 확인해주세요.")
            }
            guard !restartingTerminal(original.id) else { throw RemoteHTTPError(409,"선택한 탭을 다시 시작하고 있습니다.",diagnostics:["delivery":"not_started","retryable":"true"]) }
            guard !sendingMessages.contains(original.id), !remoteInputStopped else { throw RemoteHTTPError(409, "메시지를 전달하고 있습니다. 잠시 후 다시 확인해주세요.") }
            sendingMessages.insert(original.id); defer { sendingMessages.remove(original.id) }
            for attempt in 0..<3 {
                if attempt > 0, codexStatusQuery {
                    try await waitForGroupStatusInput(original, backgroundOnly: backgroundOnly)
                }
                let frame: RemoteTerminalFrame
                do { frame = try await remoteTerminal(sessionID: original.id, realtime:true, textOnly:textOnly, requireFresh: textOnly) }
                catch { throw Self.beforeTerminalWrite(error) }
                guard let current = sessions[original.id], current.pid == original.pid, current.started == original.started,
                      current.tty == original.tty, current.terminal == original.terminal,
                      current.bridgeID == original.bridgeID, current.terminalID == original.terminalID,
                      (codexStatusQuery ? codexGroupStatusEligible(current) : !current.pendingInTerminal && current.phase != .approval), frame.inputReason == nil,
                      !RemoteMessageReadiness.hasMenu(frame.screen, agent: current.agent) else {
                    throw RemoteHTTPError(409, "원본 터미널의 연결이나 질문 상태가 바뀌었습니다. 현재 화면을 확인해주세요.")
                }
                if let supplied = object["streamID"] as? String, supplied != frame.streamID {
                    throw RemoteHTTPError(409, "원본 터미널 연결이 바뀌었습니다. 같은 세션을 다시 연결해주세요.")
                }
                var input: JSONObject = ["sessionID": original.id, "revision": frame.revision, "text": text]
                var submitSeparately = false
                if (codexStatusQuery || questionAuthorization != nil), frame.keys.contains("submit") {
                    // A checked submit binds the write to the exact empty composer.
                    input["kind"] = "submit"
                } else if frame.keys.contains("message"), let stream = frame.streamID {
                    input["kind"] = "message"; input["relay"] = true; input["streamID"] = stream
                } else if frame.keys.contains("submit") { input["kind"] = "submit" }
                else if frame.keys.contains("characters"), frame.keys.contains("enter"), let stream = frame.streamID {
                    guard !text.contains("\n"), !text.contains("\r") else { throw RemoteHTTPError(400, "이 원본 연결에는 한 줄 메시지를 입력해주세요. 작성한 내용은 보관합니다.") }
                    input["kind"] = "characters"; input["relay"] = true; input["streamID"] = stream; submitSeparately = true
                }
                else { throw RemoteHTTPError(409, "이 원본의 메시지 전송 연결을 확인해주세요. 작성한 내용은 보관합니다.") }
                var textWasSent = false
                do {
                    do { try await preflight?(frame) }
                    catch { throw Self.beforeTerminalWrite(error) }
                    let splitCommand = submitSeparately && !callerConfirmsCommand && !codexStatusQuery
                        ? TerminalSlashCommand(text, session: original, before: frame.screen) : nil
                    let previousThread = await slashConversationID(splitCommand, session: original)
                    let history = await slashHistory(splitCommand, session: original)
                    if splitCommand != nil, !Self.emptyGroupComposer(frame.screen, agent: original.agent) {
                        throw RemoteHTTPError(409, "슬래시 명령을 보낼 빈 입력창을 확인하지 못했습니다.", diagnostics: ["delivery": "not_started"])
                    }
                    let statusSubmit = codexStatusQuery && !submitSeparately
                    if statusSubmit || backgroundOnly || callerConfirmsCommand || questionAuthorization != nil {
                        _ = try await remoteInput(input, automaticAuthorization: questionAuthorization,
                            authorizationSource: "Codex 질문 응답", codexStatusQuery: statusSubmit, backgroundOnly: backgroundOnly, callerConfirmsCommand: callerConfirmsCommand)
                    } else { _ = try await remoteInput(input) }
                    if submitSeparately {
                        textWasSent = true; outcome = "unknown"
                        let next = try await remoteTerminal(sessionID: original.id, realtime: true, textOnly: textOnly, requireFresh: textOnly)
                        guard next.streamID == frame.streamID, next.inputReason == nil,
                              !RemoteMessageReadiness.hasMenu(next.screen, agent: original.agent),
                              let current = sessions[original.id],
                              (codexStatusQuery ? codexGroupStatusEligible(current) : !current.pendingInTerminal && current.phase != .approval) else {
                            throw RemoteHTTPError(409, "문자는 전달했지만 원본의 입력 상태가 바뀌어 Enter를 보내지 않았습니다. 원본 화면을 확인해주세요.")
                        }
                        if let splitCommand, !splitCommand.ownsDraft(next.screen) {
                            throw RemoteHTTPError(409, "원래 탭에서 명령 초안을 확인하지 못해 제출을 보류했습니다.", diagnostics: ["delivery": "unknown", "execution": "unconfirmed"])
                        }
                        if codexStatusQuery {
                            guard !(await nativeUserInputHasPriority(original.id,backgroundOnly:backgroundOnly)), !snapshot.paused,
                                  PromptDetector.normalizedLines(next.screen).last(where: { $0.hasPrefix("›") || $0.hasPrefix("»") })?.dropFirst().trimmingCharacters(in: .whitespaces) == text else {
                                throw RemoteHTTPError(409, "Codex 조회 명령의 입력을 확인하지 못해 Enter를 보내지 않았습니다.")
                            }
                        }
                        let enter: JSONObject = ["sessionID": original.id, "revision": next.revision, "streamID": next.streamID!, "relay": true, "kind": "enter"]
                        if backgroundOnly || questionAuthorization != nil {
                            _ = try await remoteInput(enter, automaticAuthorization: questionAuthorization,
                                authorizationSource: "Codex 질문 응답", backgroundOnly: backgroundOnly)
                        } else { _ = try await remoteInput(enter) }
                    }
                    if let splitCommand {
                        try await confirmSlashCommand(splitCommand, original: original, stream: frame.streamID, previousThread: previousThread, history: history)
                    }
                    if !callerConfirmsCommand && !codexStatusQuery && TerminalSlashCommand.commandName(in: text) != nil {
                        return ["ok": true, "transport": "terminal", "execution": "confirmed", "message": "원래 CLI에서 명령 실행을 확인했습니다."]
                    }
                    return ["ok": true, "transport": "terminal", "message": "같은 원본 터미널에 메시지를 전달했습니다."]
                } catch let error as RemoteHTTPError {
                    if textWasSent {
                        var diagnostics = error.diagnostics ?? [:]; diagnostics["delivery"] = "unknown"
                        throw RemoteHTTPError(error.status, error.localizedDescription, diagnostics: diagnostics)
                    }
                    outcome = error.diagnostics?["delivery"] ?? "unknown"
                    if outcome == "not_started", error.diagnostics?["retryable"] == "true", attempt < 2 {
                        try await Task.sleep(for:.milliseconds(150 * (attempt + 1)))
                        continue
                    }
                    throw error
                }
            }
            throw RemoteHTTPError(409, "최신 원본 화면을 확인하고 다시 보내주세요.")
        } catch {
            var diagnostics = (error as? RemoteHTTPError)?.diagnostics ?? [:]
            if diagnostics["delivery"] == nil { diagnostics["delivery"] = outcome }
            throw RemoteHTTPError((error as? RemoteHTTPError)?.status ?? 409, error.localizedDescription, diagnostics: diagnostics)
        }
    }
    func remoteUserInputHasPriority(_ id: String) -> Bool {
        remoteInputSessions.contains(id) || remoteInputUntil[id].map { Date() < $0 } == true
    }
    func nativeUserInputHasPriority(_ id:String) -> Bool {
        sessions[id].map {AutomationIPC.shared.blocksWrites($0.terminal.title) || nativeKeyboardActivity.hasPriority(terminal:$0.terminal) || testScreens.remoteControl.hasInputPriority(terminal:$0.terminal)} ?? false
    }
    func nativeUserInputHasPriority(_ id:String,backgroundOnly:Bool, serverCallback:Bool = false) async -> Bool {
        guard let session = sessions[id] else { return false }
        await nativeKeyboardActivity.waitForSample(session.terminal)
        guard backgroundOnly else { return nativeUserInputHasPriority(id) }
        if testScreens.remoteControl.hasInputPriority(terminal:session.terminal) { return true }
        if serverCallback && nativeKeyboardActivity.confirmedBackground(session.terminal) { return false }
        if AutomationIPC.shared.blocksWrites(session.terminal.title) { return true }
        let keyboard=nativeKeyboardActivity
        return await Task.detached(priority:.userInitiated) {keyboard.hasPriority(terminal:session.terminal,tty:session.tty)}.value
    }
    func userInputHasPriority(_ id:String) -> Bool {
        restartingTerminal(id) || settingSessionPolicy(id) || codexAccountInputHeld(id) || changingGoals.contains(id) || remoteUserInputHasPriority(id) || nativeUserInputHasPriority(id)
    }
    func userInputHasPriority(_ id:String,backgroundOnly:Bool, serverCallback:Bool = false) async -> Bool {
        if restartingTerminal(id) || settingSessionPolicy(id) || codexAccountInputHeld(id) || changingGoals.contains(id) || remoteUserInputHasPriority(id) {return true}
        let native=await nativeUserInputHasPriority(id,backgroundOnly:backgroundOnly,serverCallback:serverCallback)
        return native || restartingTerminal(id) || settingSessionPolicy(id) || codexAccountInputHeld(id) || changingGoals.contains(id) || remoteUserInputHasPriority(id)
    }
    func remoteTerminalObservation(sessionID: String) -> RemoteTerminalObservation {
        if remoteTerminalChanges[sessionID] == nil { remoteTerminalChanges[sessionID] = RemoteTerminalChangeSignal() }
        let observation = remoteTerminalChanges[sessionID]!.observe()
        if let host = sessions[sessionID].flatMap({ ScreenHost(kind: $0.terminal) }) {
            unchangedScreenReads[host] = 0
            requestScreenRefresh(host, ids: [sessionID])
        }
        if sessions[sessionID]?.terminal == .terminal {
            observation.observeNativeCursor { [weak self] in
                Task { @MainActor [weak self] in self?.invalidateRemoteRead(sessionID) }
            }
        }
        return observation
    }
    func remoteTerminalNeedsResponsiveRead(_ id: String) -> Bool {
        // New screen contents arrive through the host's change signal. Force
        // short confirmation reads only while a user or approval input is in
        // flight, not merely because the CLI is doing work in the background.
        remoteUserInputHasPriority(id) || automaticInputBusy(id)
    }
}
