import Foundation
import AutoApproveCore

// This must link the optimized Core objects. The debug build also passed
// when the shipped coordinator started every turn but retained no replies.
@main struct AccountResumeReleaseCheck {
    @MainActor static func main() async {
        do {
            for mode in [Mode.immediate, .suspended, .partial] {
                try await check(mode)
            }
            print("PASS release account switch: four Goals then one conversation, partial replies and journal restoration")
        } catch {
            print("FAIL release account switch", error.localizedDescription)
            exit(1)
        }
    }

    enum Mode { case immediate, suspended, partial }

    @MainActor private static func check(_ mode: Mode) async throws {
        let ids = (0..<5).map { String(format: "00000000-0000-4000-8000-%012d", $0) }
        let target = CodexAccountTransitionTarget(home: "/fixture", executable: "/fixture/codex")
        var threads = ids.map { id in
            let goal = id == ids.last ? nil : CodexGoal(threadId: id, objective: "fixture", status: .active, createdAt: 1, updatedAt: 1)
            return CodexAccountTransitionThread(id: id, turnID: "turn-" + id, active: true,
                blocker: goal == nil ? nil : "활성 Goal", continuable: true, goal: goal)
        }
        var journal = CodexAccountTransitionState()
        var stopped = [String](), dispatched = [String](), restarts = 0
        var running = 0, overlapped = false, missingReceipt = false
        let services = CodexAccountTransitionServices(observe: { _ in
            .init(savedAccount: "new", serverAccount: restarts == 0 ? "old" : "new",
                  serverID: restarts == 0 ? "before" : "after", threads: restarts == 0 ? threads : [])
        }, interrupt: { _, _, id, turn in
            if journal.reservations[id] != turn { missingReceipt = true }
            stopped.append(id)
            let index = ids.firstIndex(of: id)!
            threads[index].active = false
            threads[index].blocker = nil
            threads[index].goal?.status = .paused
        }, restart: { _, _ in restarts += 1 }, verify: { _, windows, _ in windows.count },
        resume: { _, _, original, receipt in
            let id = original.id
            if journal.resumeReservations?[id] != receipt { missingReceipt = true }
            if original.goal == nil && (running != 0 || dispatched.count != 4) { overlapped = true }
            dispatched.append(id)
            running += 1
            defer { running -= 1 }
            if mode != .immediate { await Task.yield() }
            if mode == .partial {
                if id == ids[0] { throw AppError.message("Simulated lost acknowledgement") }
                if id == ids[1] { return .skipped }
            }
            return original.goal == nil ? .conversation : .goal
        })
        func controller(_ saved: CodexAccountTransitionState?) -> CodexAccountTransitionCoordinator {
            CodexAccountTransitionCoordinator(target: target, state: saved, services: services, save: { journal = $0 })
        }
        let coordinator = controller(nil)
        for _ in 0..<12 {
            await coordinator.check()
            if journal.phase == .complete { break }
        }
        var expected = Dictionary(uniqueKeysWithValues: ids.map { ($0, CodexAccountContinuationResult.goal) })
        expected[ids[4]] = .conversation
        if mode == .partial {
            expected.removeValue(forKey: ids[0])
            expected[ids[1]] = .skipped
        }
        let restored = try JSONDecoder().decode(CodexAccountTransitionState.self, from: JSONEncoder().encode(journal))
        let reloaded = controller(restored)
        await reloaded.check()
        guard restored.phase == .complete, !reloaded.state.held, restarts == 1,
              stopped.sorted() == ids, dispatched.sorted() == ids, !overlapped, !missingReceipt,
              restored.resumeReservations?.count == ids.count, restored.resumeResults == expected else {
            throw AppError.message("Mode \(mode) dispatched \(dispatched.count) and saved \(restored.resumeResults?.count ?? 0) of \(expected.count) expected replies")
        }
    }
}
