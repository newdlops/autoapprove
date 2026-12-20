import Foundation
@testable import AutoApproveCore

@main struct AccountTransitionScaleCheck {
    @MainActor static func main() async throws {
        for loseAcknowledgement in [false, true] {
            try await run(loseAcknowledgement: loseAcknowledgement)
        }
        try await checkPolling()
        try await checkSignatureBoundaries()
        print("Verified 32 sessions, bounded concurrent stops and resumes, scoped signatures, paced waits, family ordering and persisted recovery")
    }

    @MainActor private static func run(loseAcknowledgement: Bool) async throws {
        let ids = (0..<32).map { String(format: "session-%02d", $0) }
        var threads = ids.map { CodexAccountTransitionThread(id: $0, turnID: "turn-" + $0, active: true, continuable: true) }
        let witnesses = ids.indices.map { CodexAccountTransitionWitness(pid: Int32($0 + 1), started: "fixture", tty: "/fixture/tty" + String($0), threadID: ids[$0]) }
        let target = CodexAccountTransitionTarget(home: "/fixture", executable: "codex", witnesses: witnesses)
        var journal = CodexAccountTransitionState()
        var calls: [String: Int] = [:], resumptions: [String: Int] = [:]
        var inFlight = 0, peak = 0, restartAttempts = 0, restarts = 0, verifications = 0
        var resuming = Set<String>(), peakResumes = 0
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
                precondition(resuming.insert(original.id).inserted)
                peakResumes = max(peakResumes, resuming.count)
                defer { resuming.remove(original.id) }
                try await Task.sleep(for: .milliseconds(original.id == ids[0] ? 10 : 2))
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
        precondition(peakResumes == 4 && resuming.isEmpty)
        precondition(calls[ids[0]] == 2 && resumptions[ids[0]] == 2)
        precondition(ids.dropFirst().allSatisfy { calls[$0] == 1 && resumptions[$0] == 1 })
        precondition(journal.verified == ids.count && journal.resumeResults?.count == (loseAcknowledgement ? 31 : 32))
        precondition(journal.phase == .complete && !journal.held)
        if loseAcknowledgement { precondition(journal.detail.contains("작업 1개는 재개 응답")) }
    }

    /// Drive the real poller. A pending stop must wait for a signal or timer,
    /// but no fixed delay belongs between successfully verified phases.
    @MainActor private static func checkPolling() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/aa-switch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root)
        try paths.prepare()
        let home = try CodexAccountTransitionTarget.canonicalHome(root.path)
        let store = try AuditStore(path: paths.database)
        try store.set("codexAccountTransitionEnabled", "true")
        let target = CodexAccountTransitionTarget(home: home, executable: "/fixture/codex")
        let ids = ["a", "b", "c", "d", "e", "f", "g"]
        var threads = ids.map { CodexAccountTransitionThread(id: $0, turnID: "turn-" + $0, active: true, continuable: true) }
        threads[3].subagent = .init(rootThreadID: "c", parentThreadID: "c", rootCwd: home)
        for i in 3...5 {
            threads[i].goal = .init(threadId: ids[i], objective: "owned", status: .active, createdAt: 1, updatedAt: 1)
        }
        var reads = 0, restarts = 0, stops = Set<String>(), resumed = Set<String>()
        var inFlight = Set<String>(), overlap = Set<String>()
        var signatures: CodexAccountTransitionTarget.Signatures?
        func checkScope(_ request: CodexAccountTransitionTarget) {
            precondition(request == target && target.signatures == nil)
            if signatures == nil { signatures = request.signatures }
            precondition(signatures != nil && request.signatures === signatures)
        }
        let services = CodexAccountTransitionServices(observe: { request in
            checkScope(request)
            reads += 1
            return .init(savedAccount: "new", serverAccount: restarts == 0 ? "old" : "new",
                         serverID: restarts == 0 ? "before" : "after", threads: restarts == 0 ? threads : [])
        }, interrupt: { request, _, id, _ in
            checkScope(request)
            precondition(stops.insert(id).inserted)
        }, restart: { request, _ in
            checkScope(request)
            precondition(stops.count == ids.count && !threads.contains(where: \.active))
            restarts += 1
        }, verify: { request, _, _ in
            checkScope(request)
            return 0
        }, resume: { request, _, thread, _ in
            checkScope(request)
            let id = thread.id
            let peers: Set<String> = ["a", "b"].contains(id) ? ["a", "b"] : ["e", "f"].contains(id) ? ["e", "f"] : [id]
            precondition(resumed.insert(id).inserted && inFlight.isSubset(of: peers))
            if id == "d" { precondition(resumed.contains("c")) }
            inFlight.insert(id)
            if inFlight.count > 1 { overlap.formUnion(inFlight) }
            defer { inFlight.remove(id) }
            try await Task.sleep(for: .milliseconds(10))
            return thread.goal == nil ? .conversation : .goal
        })
        let engine = try ApprovalEngine(paths: paths, processReader: { [] }, codexAccountTransitions: services,
                                        codexAccountTargets: { _ in [target] })
        defer { engine.stop() }
        engine.startCodexAccountTransitionPolling()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while reads < 2 && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(150))
        precondition(reads == 2 && stops.count == ids.count && restarts == 0, "An unchanged stop must not busy-poll")
        for i in threads.indices {
            threads[i].active = false
            threads[i].goal?.status = .paused
        }
        engine.codexAccountTransitionSignal.notify()
        while engine.codexAccountTransitionStates[home]?.phase != .complete && .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(engine.codexAccountTransitionStates[home]?.phase == .complete && restarts == 1)
        precondition(resumed == Set(ids) && overlap == ["a", "b", "e", "f"])
    }

    @MainActor private static func checkSignatureBoundaries() async throws {
        let target = CodexAccountTransitionTarget(home: "/fixture", executable: "/fixture/codex")
        var scopes = [CodexAccountTransitionTarget.Signatures]()
        var fail = false
        let services = CodexAccountTransitionServices(observe: { request in
            guard let scope = request.signatures else { preconditionFailure("Missing signature scope") }
            scopes.append(scope)
            if fail { throw AppError.message("Fixture unavailable") }
            return .init(savedAccount: "new", serverAccount: "old", serverID: "original", threads: [])
        }, interrupt: { _, _, _, _ in preconditionFailure() },
           restart: { _, _ in preconditionFailure() }, verify: { _, _, _ in preconditionFailure() })
        let controller = CodexAccountTransitionCoordinator(target: target, services: services, save: { _ in })
        let login = UUID().uuidString
        await controller.check(loginRequestID: login)
        try controller.cancel()
        await controller.check(loginRequestID: UUID().uuidString)
        precondition(scopes.count == 2 && scopes[0] !== scopes[1])
        fail = true
        await controller.check()
        precondition(controller.state.phase == .review && scopes[1] === scopes[2])
        await controller.check()
        precondition(scopes[2] !== scopes[3], "A review must revalidate the executable")
        let restored = CodexAccountTransitionCoordinator(target: target, state: controller.state, services: services, save: { _ in })
        await restored.check()
        precondition(scopes[3] !== scopes[4] && restored.target.signatures == nil)
    }
}
