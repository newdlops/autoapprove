import SwiftUI
import AutoApproveCore

struct CodexApprovalConnectionView: View {
    @Environment(\.automationWindowVisible) private var windowVisible
    let session: AgentSession
    let engine: ApprovalEngine
    @State private var choices: [CodexQueueConversation] = []
    @State private var selection = ""
    @State private var loading = false
    @State private var error: String?
    @State private var loaded = false
    @State private var showConnection = false

    private var liveSubagents: [CodexThreadActivity] {
        guard let activity = session.codexActivity else { return [] }
        return activity.children
    }

    var body: some View {
        let subagents = liveSubagents
        return VStack(alignment: .leading, spacing: 10) {
            Button { showConnection.toggle() } label: {
                Label("대화 연결 확인", systemImage: showConnection ? "chevron.down" : "chevron.right")
            }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            if showConnection {
                VStack(alignment: .leading, spacing: 8) {
                    if let binding = session.codexApprovalBinding {
                        Text(binding.title).font(.caption).fixedSize(horizontal: false, vertical: true)
                        Text(binding.threadID).font(.caption.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(binding.status).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("현재 세션의 대화가 다르게 연결된 경우에만 변경하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !choices.isEmpty {
                        Picker("이 세션의 대화", selection: $selection) {
                            Text("대화를 선택하세요").tag("")
                            ForEach(choices, id: \.id) { choice in Text(choice.title + " · " + choice.id).tag(choice.id) }
                        }
                        Button("선택한 대화로 변경") {
                            perform {
                                try await engine.connectCodexApprovals(sessionID: session.id, threadID: selection)
                                loaded = false
                                _ = try await engine.codexApprovalSubagents(sessionID: session.id); loaded = true
                                showConnection = false
                            }
                        }.disabled(loading || selection.isEmpty)
                    }
                    Button("다른 대화 선택") {
                        perform { choices = try await engine.codexApprovalConversations(sessionID: session.id); selection = "" }
                    }.disabled(loading)
                }.padding(.top, 6)
            }
            DisclosureGroup("서브에이전트 · \(subagents.count)개") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Spacer()
                        Button("새로고침") { refresh() }.disabled(loading)
                    }
                    if loading && !loaded { ProgressView("서브에이전트 확인 중…").controlSize(.small) }
                    if session.codexActivity == nil {
                        Text("실시간 상태 확인 중…").font(.callout).foregroundStyle(.secondary)
                    } else if subagents.isEmpty {
                        Text("현재 실행 중인 서브에이전트가 없습니다.").font(.callout).foregroundStyle(.secondary)
                    }
                    if session.codexActivity != nil {
                        CodexActivityObservationView(sessionID: session.id, engine: engine) {
                            if !loaded { loaded = true }
                            if error != nil { error = nil }
                        }
                        .id(session.id)
                    }
                    ForEach(subagents) { child in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(child.title).font(.callout.weight(.medium)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(child.phase.title).font(.caption).foregroundStyle(.secondary)
                            Text(child.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            CodexSubagentGoalView(
                                read:{try await engine.readCodexSubagentGoal(sessionID:session.id,childID:child.id)},
                                change:{try await engine.changeCodexSubagentGoal(sessionID:session.id,expected:$0,action:$1,requestID:$2)})
                                .id(session.id+"/"+(session.codexApprovalBinding?.threadID ?? "")+"/"+child.id)
                        }
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task(id: windowVisible ? session.id : nil) {
            guard windowVisible else { return }
            // Initial attachment can race server recovery. Retry observation
            // until a binding exists; its engine worker then owns polling.
            while !Task.isCancelled {
                await load()
                if engine.snapshot.sessions.first(where:{$0.id==session.id})?.codexApprovalBinding != nil {return}
                do {try await Task.sleep(for:.seconds(3))} catch {return}
            }
        }
    }
    private func refresh() { Task { await load() } }
    @MainActor private func load() async {
        guard !loading else { return }
        loading = true; error = nil
        defer { loading = false }
        do {
            try await engine.connectCurrentCodexApprovals(sessionID: session.id)
            _ = try await engine.codexApprovalSubagents(sessionID: session.id)
            try Task.checkCancellation()
            loaded = true
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        loading = true; error = nil
        Task { @MainActor in
            defer { loading = false }
            do { try await action() } catch { self.error = error.localizedDescription }
        }
    }
}

/// Keep the live timestamp (and recovery feedback) without invalidating the
/// session list, child goal controls or notification tracker on each heartbeat.
private struct CodexActivityObservationView: View {
    let sessionID: String
    let engine: ApprovalEngine
    let didObserve: () -> Void
    @State private var observedAt: Date?

    var body: some View {
        Group {
            if let observedAt {
                Text("마지막 갱신 · " + observedAt.formatted(date: .omitted, time: .standard))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onReceive(engine.$snapshot.map { snapshot in
            snapshot.sessions.first { $0.id == sessionID }?.codexActivity?.observedAt
        }.removeDuplicates()) { date in
            if observedAt != date {
                observedAt = date
                if date != nil { didObserve() }
            }
        }
    }
}
