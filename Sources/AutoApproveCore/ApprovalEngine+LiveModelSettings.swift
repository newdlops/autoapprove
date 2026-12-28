import Foundation

extension ApprovalEngine {
    /// Keep the original process and conversation for the entire sequence.
    /// A partial result must never retry, restart or send a follow-up prompt.
    public func applyLiveModelSettings(_ expected: SessionGroupLiveSession, settings: TerminalProfileExecutionSettings,
                                       choices: [SessionRestartModelChoice] = []) async throws {
        let original = expected.session, id = original.id
        let steps = try LiveSessionSetting.plan(settings, agent: original.agent, choices: choices)
        guard let host = ScreenHost(kind: original.terminal), remoteCanRead(original),
              host != .terminal || screenAdapters[host]?.backgroundInput != nil else {
            throw AppError.message("기존 탭에 입력할 수 있도록 터미널 연결을 확인해주세요.")
        }
        guard !restartInputInFlight(on: original.tty), sendingMessages.insert(id).inserted else {
            throw AppError.message("이 탭에 다른 입력을 전달하고 있습니다.")
        }
        defer { sendingMessages.remove(id) }
        let generation = remoteGeneration(original, host: host)
        let start = groupConversationStarts[id]?.since
        func validate() throws {
            try Task.checkCancellation()
            guard !remoteInputStopped, let current = sessions[id], current.agent == original.agent,
                  current.terminal == original.terminal, current.cwd == original.cwd,
                  remoteGeneration(current, host: host) == generation,
                  current.providerID == original.providerID, groupConversationStarts[id]?.since == start else {
                throw AppError.message("선택한 탭이나 대화가 변경되었습니다. 설정 창을 다시 열어주세요.")
            }
            guard current.phase != .ended, (current.agent == .claude ? current.pendingRequestID == nil : current.phase == .idle),
                  !current.pendingInTerminal, current.osPermissionWaiting != true,
                  !current.questions.contains(where: \.needsAnswer), !automaticInputBusy(id),
                  sessionRestartTasks[id] == nil, !groupWorkerActions.contains(id), !groupStatusQueries.contains(id) else {
                if original.agent == .claude { throw AppError.message("이 탭의 질문이나 입력 작업이 끝난 뒤 다시 적용해주세요.") }
                throw AppError.message("세션이 대기 상태가 되면 다시 적용해주세요.")
            }
        }
        func verifyConversation() async throws {
            try validate()
            guard !expected.providerIdentityAmbiguous,
                  let live = try await readSessionGroupSessions(runtimeID: id, reconcile: false).first,
                  !live.providerIdentityAmbiguous, live.conversationID == expected.conversationID,
                  live.providerHome == expected.providerHome else {
                throw AppError.message("기존 대화를 확인할 수 없습니다. 설정 창을 다시 열어주세요.")
            }
            try validate()
        }

        try await verifyConversation()
        var latest = await sessionModelSettings([expected])[id]
        var confirmed: [String] = []
        for step in steps {
            do {
                let frame = try await writeSetting(step, original: original, authorize: validate)
                if let visible = SessionGroupModelSettings.terminalDisplay(frame.screen, agent: original.agent, at: frame.observedAt) {
                    latest = latest?.mergingDisplay(visible) ?? visible
                }
                let receipt = try await confirmSetting(step, original: original, before: frame, authorize: validate)
                try await verifyConversation()
                var value = receipt
                if receipt.model == nil || receipt.model == latest?.model {
                    value.model = receipt.model ?? latest?.model
                    value.reasoningEffort = receipt.reasoningEffort ?? latest?.reasoningEffort
                    value.serviceTier = receipt.serviceTier ?? latest?.serviceTier
                }
                latest = value
                appliedModels = appliedModels.filter { sessions[$0.key].map { $0.phase != .ended } == true }
                appliedModels[id] = ObservedModel(value: value, generation: generation,
                    conversation: expected.conversationID ?? original.providerID)
                confirmed.append(step.title)
                screenModelChanges.send()
            } catch {
                guard !confirmed.isEmpty else { throw error }
                throw AppError.message("\(confirmed.joined(separator: "·")) 적용 완료. \(error.localizedDescription)")
            }
        }
    }

    private func writeSetting(_ step: LiveSessionSetting, original: AgentSession,
                              authorize: @escaping @MainActor () throws -> Void) async throws -> RemoteTerminalFrame {
        let id = original.id
        var retries = 3
        while true {
            try authorize()
            let frame = try await remoteTerminal(sessionID: id, realtime: true, textOnly: true, requireFresh: true)
            guard frame.keys.contains("submit"), frame.question == nil,
                  Self.groupComposerIdle(frame, agent: original.agent, forSettings: true),
                  !remoteInputSessions.contains(id), !(await nativeUserInputHasPriority(id, backgroundOnly: true)) else {
                throw AppError.message("이 탭의 빈 입력창을 확인한 뒤 다시 적용해주세요.")
            }
            do {
                _ = try await remoteInput(["sessionID": id, "revision": frame.revision, "kind": "submit", "text": step.command],
                    automaticAuthorization: authorize, authorizationSource: "세션 실행 설정", backgroundOnly: true,
                    callerConfirmsCommand: true, claudeSetting: original.agent == .claude ? step : nil)
                return frame
            } catch let error as RemoteHTTPError where original.agent == .claude && retries > 0 &&
                error.diagnostics?["delivery"] == "not_started" && error.diagnostics?["reason"] == "screen_changed" {
                // A redraw prevented the write. Never repeat a delivered or uncertain command.
                retries -= 1
                try await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    private func confirmSetting(_ step: LiveSessionSetting, original: AgentSession, before: RemoteTerminalFrame,
                                authorize: @escaping @MainActor () throws -> Void) async throws -> SessionGroupModelSettings {
        let deadline = ContinuousClock.now + .seconds(6)
        var confirmedSwitch = false
        for attempt in 0..<18 {
            try await Task.sleep(for: .milliseconds(attempt < 3 ? 120 : 360))
            guard !remoteInputStopped, ContinuousClock.now < deadline, let current = sessions[original.id],
                  current.pid == original.pid, current.started == original.started, current.tty == original.tty,
                  current.agent == original.agent, current.providerID == original.providerID,
                  current.phase != .ended, !current.pendingInTerminal else { break }
            guard let frame = try? await remoteTerminal(sessionID: original.id, realtime: true, textOnly: true, requireFresh: true),
                  frame.outputReason == nil else { continue }
            guard frame.streamID == before.streamID else { break }
            if original.agent == .claude, step.confirmsClaudeSwitch(frame.screen) {
                if confirmedSwitch { continue }
                guard frame.inputReason == nil, frame.keys.contains("enter"),
                      !remoteInputSessions.contains(original.id),
                      !(await nativeUserInputHasPriority(original.id, backgroundOnly: true)) else { break }
                do {
                    _ = try await remoteInput(["sessionID": original.id, "revision": frame.revision, "kind": "enter"],
                        automaticAuthorization: authorize, authorizationSource: "Claude Code 모델 전환", backgroundOnly: true,
                        callerConfirmsCommand: true, claudeSetting: step)
                    confirmedSwitch = true
                } catch let error as RemoteHTTPError where error.diagnostics?["delivery"] == "not_started" &&
                    error.diagnostics?["reason"] == "screen_changed" { continue }
                continue
            }
            guard frame.question == nil else { break }
            guard Self.groupComposerIdle(frame, agent: original.agent, forSettings: true) else { continue }
            if let value = try step.receipt(agent: original.agent, before: before.screen, after: frame.screen, at: frame.observedAt) {
                return value
            }
        }
        throw AppError.message("\(step.title) 변경 결과를 확인하지 못했습니다. 해당 탭에서 확인해주세요.")
    }
}
