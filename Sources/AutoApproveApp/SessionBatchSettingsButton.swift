import SwiftUI
import AutoApproveCore

@MainActor struct SessionBatchSettingsButton: View {
    let engine: ApprovalEngine
    let sessions: [AgentSession]
    let modelUpdates: WindowViewUpdates
    private struct Selection: Identifiable {
        let id = UUID()
        let sessions: [AgentSession]
    }
    @State private var selection: Selection?

    var body: some View {
        Button(sessions.allSatisfy { $0.agent == .agy } ? "모델·추론 수준 변경…" : "모델·추론 수준·속도 변경…") {
            selection = Selection(sessions: sessions)
        }
        .disabled(!sessions.contains { $0.agent != .shell && $0.phase != .ended })
        .sheet(item: $selection) { target in
            SessionBatchSettingsSheet(engine: engine, sessions: target.sessions, modelUpdates: modelUpdates)
        }
    }
}

struct SessionRestartModelPicker: View {
    let agent: AgentKind
    @Binding var model: String
    let choices: [SessionRestartModelChoice]
    let current: String?
    @State private var custom = false
    private static let customTag = "#custom"

    var body: some View {
        Picker("모델", selection: Binding(get: { custom ? Self.customTag : model }, set: { value in
            custom = value == Self.customTag
            model = custom ? "" : value
        })) {
            Text(current.map { "현재 값 유지 · " + $0 } ?? "현재 값 유지").tag("")
            ForEach(choices) { choice in
                Text(verbatim: choice.name).tag(choice.id)
            }
            Divider()
            Text("직접 입력…").tag(Self.customTag)
        }.accessibilityLabel(agent.title + " 모델")
        if custom {
            TextField("모델 ID 또는 별칭", text: $model).textFieldStyle(.roundedBorder)
        }
    }
}

@MainActor private struct SessionBatchSettingsSheet: View {
    let engine: ApprovalEngine
    let sessions: [AgentSession]
    @ObservedObject var modelUpdates: WindowViewUpdates
    @Environment(\.dismiss) private var dismiss
    @State private var options: [String: CodexSessionModelOptions] = [:]
    @State private var targets: [String: SessionGroupLiveSession] = [:]
    @State private var errors: [String: String] = [:]
    @State private var applied = Set<String>()
    @State private var loading = true
    @State private var applying = false
    @State private var model = ""
    @State private var effort = ""
    @State private var speed = ""

    @State private var claudeModel = ""
    @State private var claudeEffort = ""
    @State private var claudeSpeed = ""
    @State private var agyModel = ""
    @State private var agyEffort = ""

    @State private var claudeChoices: [SessionRestartModelChoice] = []
    @State private var agyChoices: [SessionRestartModelChoice] = []
    @State private var agyError: String?
    @State private var agyRequest = 0

    private func count(_ agent: AgentKind) -> Int { sessions.filter { $0.agent == agent && $0.phase != .ended }.count }
    private func selectedSettings(_ agent: AgentKind) -> TerminalProfileExecutionSettings {
        let name = (agent == .claude ? claudeModel : agyModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let level = agent == .claude ? claudeEffort : agyEffort
        return .init(model: name.isEmpty ? nil : name, reasoningEffort: level.isEmpty ? nil : level,
                     serviceTier: agent == .claude && !claudeSpeed.isEmpty ? claudeSpeed : nil)
    }
    private var codexChanged: Bool { !options.isEmpty && (!model.isEmpty || !effort.isEmpty || !speed.isEmpty) }
    private var hasChanges: Bool {
        codexChanged || [.claude, .agy].contains { count($0) > 0 && !selectedSettings($0).isEmpty }
    }

    private func common(_ values: [[String]]) -> [String] {
        guard let first = values.first else { return [] }
        let others = values.dropFirst().map(Set.init)
        return first.filter { value in others.allSatisfy { $0.contains(value) } }
    }
    private func currentCodexValue(_ read: (CodexSessionModelOptions) -> String?) -> String? {
        guard !loading else { return nil }
        return WindowViewUpdates.currentSetting(options.values.map(read), expectedCount: count(.codex))
    }
    private func current(_ agent: AgentKind, _ read: (String) -> String?) -> String? {
        let active = sessions.filter { $0.agent == agent && $0.phase != .ended }
        return WindowViewUpdates.currentSetting(active.map { read($0.id) }, expectedCount: active.count)
    }
    private var modelIDs: [String] { common(options.values.map { $0.models.map(\.id) }).sorted() }
    private var selectedModels: [CodexSessionModelOptions.Model?] {
        options.values.map { session in session.models.first { $0.id == (model.isEmpty ? session.currentModel : model) } }
    }
    private var effortIDs: [String] { common(selectedModels.map { $0?.efforts ?? [] }) }
    private var speedIDs: [String] {
        common(selectedModels.map { option in CodexProcessingSpeed.allCases.filter { option?.speeds.contains($0) == true }.map(\.rawValue) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("세션 실행 설정").font(.title2.bold())
            if sessions.count == 1, let session = sessions.first {
                Text(session.project + " · " + session.tty).lineLimit(2).foregroundStyle(.secondary)
            } else {
                Text("선택한 세션 \(sessions.count)개").foregroundStyle(.secondary)
            }
            if sessions.count == 1, let session = sessions.first {
                speedControl(session.agent)
                    .disabled(loading || applying || (session.agent == .codex && options.isEmpty))
            }
            Form {
                if count(.codex) > 0 {
                    Section("Codex · \(options.count)개 연결") {
                        picker("모델", value: $model, choices: modelIDs, current: currentCodexValue(\.currentModel))
                        picker("추론 수준", value: $effort, choices: effortIDs, current: currentCodexValue(\.currentEffort))
                        if sessions.count > 1 { speedControl(.codex) }
                    }.disabled(options.isEmpty)
                }
                if count(.claude) > 0 {
                    Section("Claude Code · \(count(.claude))개") {
                        SessionRestartModelPicker(agent: .claude, model: $claudeModel, choices: claudeChoices,
                                                  current: current(.claude) { modelUpdates.displayValue($0)?.model })
                        picker("추론 수준", value: $claudeEffort, choices: ["low", "medium", "high", "xhigh", "max"],
                               current: current(.claude) { modelUpdates.displayValue($0)?.reasoningEffort })
                        if sessions.count > 1 { speedControl(.claude) }
                        Text("Fast는 해당 모델과 계정이 지원할 때 적용됩니다.").font(.caption).foregroundStyle(.secondary)
                    }.task {
                        let targets = sessions
                        let choices = await Task.detached(priority: .userInitiated) { SessionRestartModelChoice.loadClaude(sessions: targets) }.value
                        if !Task.isCancelled { claudeChoices = choices }
                    }
                }
                if count(.agy) > 0 {
                    Section("Antigravity · \(count(.agy))개") {
                        SessionRestartModelPicker(agent: .agy, model: $agyModel, choices: agyChoices,
                                                  current: current(.agy) { modelUpdates.displayValue($0)?.model })
                        if let agyError {
                            HStack {
                                Text(agyError).font(.caption).foregroundStyle(.secondary)
                                Button("다시 시도") { agyRequest += 1 }
                            }
                        } else if agyChoices.isEmpty {
                            ProgressView("모델 목록 불러오는 중…").controlSize(.small)
                        }
                        picker("추론 수준", value: $agyEffort, choices: ["low", "medium", "high", "xhigh", "max"],
                               current: current(.agy) { modelUpdates.displayValue($0)?.reasoningEffort })
                        if sessions.count > 1 { speedControl(.agy) }
                    }.task(id: agyRequest) {
                        agyError = nil
                        do {
                            let target = sessions.first { $0.agent == .agy && $0.phase != .ended }
                            let choices = try await Task.detached(priority: .userInitiated) { try SessionRestartModelChoice.loadAgy(session: target) }.value
                            if !Task.isCancelled { agyChoices = choices }
                        } catch {
                            if !Task.isCancelled { agyError = error.localizedDescription }
                        }
                    }
                }
            }.formStyle(.grouped).disabled(loading || applying)
            .onChange(of: model) { _, _ in
                if !effortIDs.contains(effort) { effort = "" }
                if !speedIDs.contains(speed) { speed = "" }
            }
            if count(.claude) + count(.agy) > 0 {
                Text(settingsNotice)
                    .font(.callout).foregroundStyle(.secondary)
            }
            if loading || applying {
                ProgressView(loading ? "세션별 지원 설정 확인 중…" : "선택한 세션에 적용 중…").controlSize(.small)
            }
            if !errors.isEmpty || !applied.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(sessions) { session in
                            if let reason = errors[session.id] {
                                Label(session.project + " · " + session.tty + " · " + reason, systemImage: "exclamationmark.circle")
                            } else if applied.contains(session.id) {
                                Label(session.project + " · " + session.tty + " · 적용 완료", systemImage: "checkmark.circle")
                            }
                        }
                    }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(100, CGFloat(errors.count + applied.count) * 26 + 12))
            }
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.disabled(applying)
                Button("적용") { Task { await apply() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(loading || applying || !hasChanges)
            }
        }.padding(20).frame(width: 480, height: min(660, 350 + CGFloat([AgentKind.codex, .claude, .agy].filter { count($0) > 0 }.count) * 115)).interactiveDismissDisabled(applying)
        .task {
            let observed = count(.claude) + count(.agy) > 0 ? await modelUpdates.refreshModels(engine) : []
            for session in sessions {
                guard !Task.isCancelled else { return }
                guard session.phase != .ended, session.agent != .shell else {
                    errors[session.id] = "실행 설정을 변경할 수 없는 세션입니다."; continue
                }
                guard session.agent == .codex else {
                    targets[session.id] = observed.first { $0.id == session.id }
                    continue
                }
                do { options[session.id] = try await engine.codexModelOptions(session.id) }
                catch { errors[session.id] = error.localizedDescription }
            }
            loading = false
        }
    }
    private var settingsNotice: String {
        let timing: String
        if count(.claude) == 0 { timing = "Antigravity는 대기 중인 탭에서 바로 변경합니다." }
        else if count(.agy) == 0 { timing = "Claude Code는 입력창이 비어 있으면 응답 중에도 변경할 수 있습니다." }
        else { timing = "Claude Code는 입력창이 비었을 때, Antigravity는 대기 중에 변경합니다." }
        return timing + " 새 세션의 기본값도 바뀔 수 있습니다."
    }
    @ViewBuilder private func speedControl(_ agent: AgentKind) -> some View {
        switch agent {
        case .codex:
            let title = currentCodexValue { $0.currentSpeed?.title } ?? (sessions.count == 1 ? current(.codex, modelUpdates.speedTitle) : nil)
            picker("처리 속도", value: $speed, choices: speedIDs, current: title, speedTitles: true)
        case .claude:
            picker("처리 속도", value: $claudeSpeed, choices: ["default", "priority"], current: current(.claude, modelUpdates.speedTitle), speedTitles: true)
        case .agy:
            LabeledContent("처리 속도", value: "CLI에서 설정 미지원")
        case .shell:
            EmptyView()
        }
    }

    private func picker(_ title: String, value: Binding<String>, choices: [String], current: String? = nil, speedTitles: Bool = false) -> some View {
        Picker(title, selection: value) {
            Text(current.map { "현재 값 유지 · " + $0 } ?? "현재 값 유지").tag("")
            ForEach(choices, id: \.self) { choice in
                Text(speedTitles ? (CodexProcessingSpeed(rawValue: choice)?.title ?? choice) : choice).tag(choice)
            }
        }
    }
    private func apply() async {
        guard !applying else { return }
        applying = true
        defer { applying = false }
        applied.removeAll()
        for session in sessions {
            guard session.phase != .ended, session.agent != .shell else { continue }
            do {
                if session.agent == .codex {
                    guard codexChanged, let expected = options[session.id] else { continue }
                    options[session.id] = try await engine.applyCodexModelSettings(session.id, expected: expected,
                        model: model.isEmpty ? nil : model, effort: effort.isEmpty ? nil : effort, speed: CodexProcessingSpeed(rawValue: speed))
                } else {
                    let settings = selectedSettings(session.agent)
                    guard !settings.isEmpty else { continue }
                    guard let target = targets[session.id] else {
                        throw AppError.message("현재 세션을 확인할 수 없습니다. 설정 창을 다시 열어주세요.")
                    }
                    try await engine.applyLiveModelSettings(target, settings: settings, choices: session.agent == .agy ? agyChoices : claudeChoices)
                }
                errors.removeValue(forKey: session.id)
                applied.insert(session.id)
            } catch { errors[session.id] = error.localizedDescription }
        }
        await modelUpdates.refreshModels(engine)
    }
}
