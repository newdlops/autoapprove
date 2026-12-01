import SwiftUI
import AutoApproveCore

@MainActor struct CodexSpeedPicker: View {
    let title: String
    let load: () async throws -> CodexSpeedSettings
    let apply: (CodexSpeedSettings, CodexProcessingSpeed) async throws -> CodexSpeedSettings
    @State private var expanded = false
    @State private var value: CodexSpeedSettings?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if let value {
                            Picker("속도", selection: Binding(get: { value.tier ?? "" }, set: { raw in
                                if let speed = CodexProcessingSpeed(rawValue: raw) {
                                    Task { await update { try await apply(value, speed) } }
                                }
                            })) {
                                if CodexProcessingSpeed(rawValue: value.tier ?? "") == nil {
                                    Text(value.tier ?? "현재 속도 미확인").tag(value.tier ?? "")
                                }
                                ForEach(CodexProcessingSpeed.allCases, id: \.self) { speed in
                                    Text(speed.title).tag(speed.rawValue).disabled(!value.available.contains(speed))
                                }
                            }
                            .labelsHidden().accessibilityLabel(title).disabled(busy)
                        }
                        if busy { ProgressView().controlSize(.small).accessibilityLabel("처리 속도 확인 중") }
                        Button("다시 확인", systemImage: "arrow.clockwise") { Task { await update(load) } }
                            .labelStyle(.iconOnly).disabled(busy).help("현재 모델과 적용된 처리 속도를 다시 확인합니다.")
                    }
                    if let value {
                        Text([value.model, value.threadID == nil ? "이 로그인 홈에서 새로 시작하는 세션에 적용됩니다." : "이 대화의 다음 요청부터 적용됩니다."].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .task { await update(load) }
            }
        } label: { Text(title).font(.callout.weight(.medium)) }
    }

    private func update(_ operation: () async throws -> CodexSpeedSettings) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let fresh = try await operation()
            if !Task.isCancelled { value = fresh }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
