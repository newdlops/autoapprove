import Foundation
import AutoApproveCore

@main struct AccountTransitionScaleCheck {
    @MainActor static func main() async throws {
        for loseAcknowledgement in [false, true] {
            try await run(loseAcknowledgement: loseAcknowledgement)
        }
        print("Verified 32 sessions, bounded concurrent stops, safe retries, persisted recovery and independent continuations")
    }

    @MainActor private static func run(loseAcknowledgement: Bool) async throws {
        let ids = (0..<32).map { String(format: "session-%02d", $0) }
        var threads = ids.map { CodexAccountTransitionThread(id: $0, turnID: "turn-" + $0, active: true, continuable: true) }
        let witnesses = ids.indices.map { CodexAccountTransitionWitness(pid: Int32($0 + 1), started: "fixture", tty: "/fixture/tty" + String($0), threadID: ids[$0]) }
        let target = CodexAccountTransitionTarget(home: "/fixture", executable: "codex", witnesses: witnesses)
        var journal = CodexAccountTransitionState()
        var calls: [String: Int] = [:], resumptions: [String: Int] = [:]
        var inFlight = 0, peak = 0, restartAttempts = 0, restarts = 0, verifications = 0
        var restored = false
        let failure = AppError.message("fixture transport failure")
        let services = CodexAccountTransitionServices(
            observe: { _ in
                .init(savedAccount: "new", serverAccount: restarts == 0 ? "old" : "new",
                      serverID: restarts == 0 ? "original" : "replacement", threads: restarts == 0 ? threads : [])
            }, interrupt: { _, _, id, turn in
                precondition(journal.reservations[id] == turn)
                inFlight += 1
                peak = max(peak, inFlight)
                defer { inFlight -= 1 }
                try await Task.sleep(for: .milliseconds(2))
                calls[id, default: 0] += 1
                if id == ids[0], calls[id] == 1 { throw CodexTransitionNotSent(cause: failure) }
                let index = ids.firstIndex(of: id)!
                threads[index].active = false
                if id == ids[1] { throw failure } // Request arrived, acknowledgement lost.
            }, restart: { _, _ in
                precondition(journal.restartReserved && threads.allSatisfy { !$0.active })
                restartAttempts += 1
                if restartAttempts == 1 { throw CodexTransitionNotSent(cause: failure) }
                restarts += 1
            }, verify: { _, windows, history in
                precondition(windows == witnesses && Set(history.map(\.id)) == Set(ids))
                verifications += 1
                return verifications == 1 ? windows.count - 1 : windows.count
            }, resume: { _, _, original, receipt in
                precondition(journal.resumeReservations?[original.id] == receipt)
                resumptions[original.id, default: 0] += 1
                if original.id == ids[0], resumptions[original.id] == 1 { throw CodexTransitionNotSent(cause: failure) }
                if loseAcknowledgement, original.id == ids[1] { throw failure }
                return .conversation
            })
        func coordinator(_ saved: CodexAccountTransitionState?) -> CodexAccountTransitionCoordinator {
            CodexAccountTransitionCoordinator(target: target, state: saved, services: services, save: { journal = $0 })
        }
        var controller = coordinator(nil)
        let login = UUID().uuidString
        for _ in 0..<30 {
            await controller.check(loginRequestID: login)
            if !restored, controller.state.phase == .review {
                precondition(calls.count == ids.count && journal.reservations[ids[0]] == nil)
                let recovered = try JSONDecoder().decode(CodexAccountTransitionState.self, from: JSONEncoder().encode(journal))
                controller = coordinator(recovered)
                restored = true
            }
            if controller.state.phase == .complete { break }
        }
        precondition(restored && peak == 4 && restartAttempts == 2 && restarts == 1 && verifications == 2)
        precondition(calls[ids[0]] == 2 && resumptions[ids[0]] == 2)
        precondition(ids.dropFirst().allSatisfy { calls[$0] == 1 && resumptions[$0] == 1 })
        precondition(journal.verified == ids.count && journal.resumeResults?.count == (loseAcknowledgement ? 31 : 32))
        precondition(journal.phase == .complete && !journal.held)
        if loseAcknowledgement { precondition(journal.detail.contains("작업 1개는 재개 응답")) }
    }
}
