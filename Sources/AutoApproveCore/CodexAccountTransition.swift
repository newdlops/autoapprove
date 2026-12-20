import Foundation

public struct CodexAccountTransitionTarget: Equatable, Sendable {
    public var home: String
    public var executable: String
    public var witnesses: [CodexAccountTransitionWitness]
    // Transient and local to a single login change. This is neither a server
    // attestation nor part of the target's membership identity.
    final class Signatures: Sendable {
        let verify = CodexOfficialExecutable.operationVerifier()
    }
    fileprivate(set) var signatures: Signatures?
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.home == rhs.home && lhs.executable == rhs.executable && lhs.witnesses == rhs.witnesses
    }
    public init(home: String, executable: String, witnesses: [CodexAccountTransitionWitness] = []) {
        self.home = home; self.executable = executable; self.witnesses = witnesses
    }
    public static func canonicalHome(_ home:String) throws -> String {
        guard home.hasPrefix("/"),home.utf8.count<=4096,!home.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else {throw AppError.message("Codex 설정 폴더의 전체 경로를 확인해주세요.")}
        return URL(fileURLWithPath:home).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
public struct CodexAccountTransitionWitness: Codable, Equatable, Sendable {
    public var pid: Int32
    public var started: String
    public var tty: String
    public var threadID: String?
    public init(pid: Int32, started: String, tty: String, threadID: String?) {
        self.pid = pid; self.started = started; self.tty = tty; self.threadID = threadID
    }
}
public struct CodexAccountTransitionSubagent:Codable,Equatable,Sendable {
    public var rootThreadID:String
    public var parentThreadID:String
    public var rootCwd:String
}
public struct CodexAccountTransitionThread: Codable, Equatable, Sendable {
    public var id: String
    public var turnID: String?
    public var turnStatus:String?
    public var active: Bool
    public var blocker: String?
    public var continuable:Bool?
    public var cwd:String?
    public var modelProvider:String?
    public var goal:CodexGoal?
    public var subagent:CodexAccountTransitionSubagent?
    var needsQuiescence:Bool {active || blocker == "활성 Goal" || blocker == "백그라운드 작업"}
    var stopToken:String {turnID ?? "__autoapprove_idle__"}
    public init(id: String, turnID: String? = nil, active: Bool = false, blocker: String? = nil,continuable:Bool?=nil,cwd:String?=nil,modelProvider:String?=nil,goal:CodexGoal?=nil,turnStatus:String?=nil,subagent:CodexAccountTransitionSubagent?=nil) {
        self.id = id; self.turnID = turnID; self.active = active; self.blocker = blocker
        self.continuable=continuable;self.cwd=cwd;self.modelProvider=modelProvider;self.goal=goal
        self.turnStatus=turnStatus
        self.subagent=subagent
    }
    public static func ==(lhs:Self,rhs:Self)->Bool {
        // Usage can flush after a Goal pauses. Its identity/lifecycle/budget
        // revision remains the authority for the restart barrier.
        lhs.id==rhs.id && lhs.turnID==rhs.turnID && lhs.turnStatus==rhs.turnStatus && lhs.active==rhs.active && lhs.blocker==rhs.blocker &&
        lhs.continuable==rhs.continuable && lhs.cwd==rhs.cwd && lhs.modelProvider==rhs.modelProvider && lhs.goal?.revision==rhs.goal?.revision && lhs.subagent==rhs.subagent
    }
}
public struct CodexAccountTransitionObservation: Sendable {
    public var savedAccount: String?
    public var serverAccount: String?
    public var serverID: String
    public var threads: [CodexAccountTransitionThread]
    public var loginRefreshRequested = false
    public init(savedAccount: String?, serverAccount: String?, serverID: String, threads: [CodexAccountTransitionThread]) {
        self.savedAccount = savedAccount; self.serverAccount = serverAccount; self.serverID = serverID; self.threads = threads
    }
}
// Live adapters report this only before their first mutating request.
package struct CodexTransitionNotSent: LocalizedError {
    let cause: Error
    package init(cause: Error) { self.cause = cause }
    package var errorDescription: String? { cause.localizedDescription }
}

@MainActor public struct CodexAccountTransitionServices {
    public var observe: (CodexAccountTransitionTarget) async throws -> CodexAccountTransitionObservation
    package var observeForIdleCheck: ((CodexAccountTransitionTarget) async throws -> CodexAccountTransitionObservation)?
    var observeAfterRestart: ((CodexAccountTransitionTarget) async throws -> CodexAccountTransitionObservation)?
    public var interrupt: (CodexAccountTransitionTarget, String, String, String) async throws -> Void
    public var restart: (CodexAccountTransitionTarget, CodexAccountTransitionObservation) async throws -> Void
    public var verify: (CodexAccountTransitionTarget, [CodexAccountTransitionWitness], [CodexAccountTransitionThread]) async throws -> Int
    public var resume:((CodexAccountTransitionTarget,CodexAccountTransitionObservation,CodexAccountTransitionThread,String) async throws -> CodexAccountContinuationResult)?
    public init(observe: @escaping (CodexAccountTransitionTarget) async throws -> CodexAccountTransitionObservation,
                interrupt: @escaping (CodexAccountTransitionTarget, String, String, String) async throws -> Void,
                restart: @escaping (CodexAccountTransitionTarget, CodexAccountTransitionObservation) async throws -> Void,
                verify: @escaping (CodexAccountTransitionTarget, [CodexAccountTransitionWitness], [CodexAccountTransitionThread]) async throws -> Int,
                resume:((CodexAccountTransitionTarget,CodexAccountTransitionObservation,CodexAccountTransitionThread,String) async throws -> CodexAccountContinuationResult)?=nil) {
        self.observe = observe; self.interrupt = interrupt; self.restart = restart; self.verify = verify
        self.resume=resume
    }
}
public struct CodexAccountTransitionState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case ready, stopping, waiting, restarting, reconnecting, resuming, complete, review, cancelled, unsupported }
    public var phase: Phase = .ready
    public var detail = "계정 변경을 기다립니다."
    public var account = ""
    public var serverID = ""
    public var originalAccount: String? = ""
    public var threads: [CodexAccountTransitionThread] = []
    public var witnesses: [CodexAccountTransitionWitness] = []
    public var reservations: [String: String] = [:]
    public var waitingThread: String?
    public var restartReserved = false
    public var since = Date()
    public var verified = 0
    public var loginRequestID: String?
    var priorityRequested: Bool?
    public var continuationHolds: [String:String]?
    public var resumeEnabled:Bool?
    public var resumeServerID:String?
    public var resumeReservations:[String:String]?
    public var resumeResults:[String:CodexAccountContinuationResult]?
    var unavailableHistoryCount: Int?
    public var held: Bool { [.stopping, .waiting, .restarting, .reconnecting, .resuming, .review].contains(phase) }
    var waitingBeforeRestart: Bool {
        [.review, .stopping, .waiting].contains(phase) && !restartReserved &&
            resumeServerID == nil && (resumeReservations ?? [:]).isEmpty
    }
    var canRefreshPreparation: Bool { waitingBeforeRestart && reservations.isEmpty }
    public var canCancel: Bool { held && ![.restarting, .reconnecting].contains(phase) }
    var prioritizesInterruption: Bool { loginRequestID != nil || priorityRequested == true }
    public init() {}
}
@MainActor public final class CodexAccountTransitionCoordinator {
    public private(set) var state: CodexAccountTransitionState
    public let target: CodexAccountTransitionTarget
    private var signatures: CodexAccountTransitionTarget.Signatures?
    private var operationTarget: CodexAccountTransitionTarget {
        var copy = target
        copy.signatures = signatures
        return copy
    }
    private let services: CodexAccountTransitionServices
    private let save: (CodexAccountTransitionState) throws -> Void
    private let changed: (CodexAccountTransitionState) -> Void
    private var checking = false
    /// Why the latest check could not read or apply a login while a finished
    /// or stopped record had to stay as it was. Never persisted; the next
    /// completed read clears it.
    public private(set) var issue: String?
    public init(target: CodexAccountTransitionTarget, state: CodexAccountTransitionState? = nil,
                services: CodexAccountTransitionServices, save: @escaping (CodexAccountTransitionState) throws -> Void,
                changed: @escaping (CodexAccountTransitionState) -> Void = { _ in }) {
        self.target = target; self.state = state ?? .init(); self.services = services; self.save = save; self.changed = changed
        if self.state.held {
            // A previous process may have written a reservation and crashed at
            // any point around its side effect. Never infer that it was unsent.
            self.state.phase = .review
            self.state.detail = "이전 전환 결과를 확인해주세요. 중단·서버 전환 명령을 다시 보내지 않았습니다."
        }
    }
    public func check(now: Date = Date(), loginRequestID: String? = nil,preStoppedGoals:[CodexAccountTransitionThread]=[], inputsDrained: () -> Bool = { true }) async {
        guard !checking else { return }
        checking = true
        defer {
            checking = false
            if !state.held || state.phase == .review || Task.isCancelled { signatures = nil }
        }
        do {
            let explicitLogin = loginRequestID != nil && loginRequestID != state.loginRequestID
            if signatures == nil || !state.held || explicitLogin || state.phase == .review {
                signatures = .init()
            }
            let target = operationTarget
            let idleCheck = !state.held && !explicitLogin && (preStoppedGoals.isEmpty || loginRequestID != nil)
            let observe = state.held && state.restartReserved ? (services.observeAfterRestart ?? services.observe)
                : idleCheck ? (services.observeForIdleCheck ?? services.observe) : services.observe
            let observed = try await observe(target)
            try Task.checkCancellation()
            issue = nil
            let replacesWaitingLogin = explicitLogin && state.waitingBeforeRestart
            if !state.held || replacesWaitingLogin {
                if state.phase == .cancelled, !explicitLogin, observed.savedAccount == nil || observed.savedAccount == state.account { return }
                if explicitLogin && observed.savedAccount == nil {
                    throw AppError.message("선택한 Codex 홈에서 새 로그인 계정을 아직 확인하지 못했습니다. 확인되는 즉시 전환을 계속합니다.")
                }
                guard let account = observed.savedAccount, account != observed.serverAccount || explicitLogin else {
                    // Preserve the completion summary until a later account
                    // change. Token refresh/session-id rotation is not a change.
                    if !state.held, state.phase != .complete {
                        state = .init()
                        state.detail = observed.savedAccount == nil ? "로그인 완료를 기다립니다. 실행 중인 작업은 유지합니다." : "현재 로그인과 서버 계정이 같습니다."
                        changed(state)
                    }
                    return
                }
                var next = CodexAccountTransitionState()
                next.phase = .stopping; next.account = account; next.serverID = observed.serverID
                next.originalAccount = observed.serverAccount; next.loginRequestID = loginRequestID
                next.priorityRequested = true
                next.resumeEnabled=services.resume != nil
                next.threads = observed.threads.sorted { $0.id < $1.id }
                if replacesWaitingLogin, state.serverID == observed.serverID {
                    // Preserve receipts for the same turn only. Old, unloaded threads cannot block the new login.
                    for index in next.threads.indices {
                        let current = next.threads[index]
                        guard state.reservations[current.id] == current.stopToken else { continue }
                        next.reservations[current.id] = current.stopToken
                        if let original = state.threads.first(where: { $0.id == current.id && $0.stopToken == current.stopToken }) {
                            next.threads[index] = original
                        }
                    }
                }
                for original in preStoppedGoals {
                    guard let i=next.threads.firstIndex(where:{$0.id==original.id}),let prior=original.goal,prior.status == .active,
                          !next.threads[i].active,next.threads[i].blocker==nil,next.threads[i].turnID==original.turnID,
                          let goal=next.threads[i].goal,goal.status == .paused,goal.threadId==prior.threadId,goal.createdAt==prior.createdAt,goal.objective==prior.objective,goal.tokenBudget==prior.tokenBudget,
                          prior.instanceID==nil || goal.instanceID==prior.instanceID else{continue}
                    next.threads[i]=original;next.reservations[original.id]=original.stopToken
                }
                next.witnesses = target.witnesses; next.since = now
                next.continuationHolds=observed.threads.filter{!$0.active}.reduce(into:[:]){$0[$1.id]=$1.stopToken}
                next.detail = "계정 변경 감지 · \(next.threads.count)개 대화의 중단을 준비 중"
                state = next
                // Publish the hold before dispatch. Reuse this observation when input has drained.
                try persist()
                guard observed.threads.contains(where: \.needsQuiescence), inputsDrained() else { return }
            }
            // Before any interrupt or restart, a changed list can be sampled again.
            // Newly active turns wait for idle rather than inheriting an old interrupt request.
            if state.canRefreshPreparation, observed.savedAccount == state.account,
               observed.serverID == state.serverID, observed.serverAccount == state.originalAccount {
                let previous = Dictionary(uniqueKeysWithValues: state.threads.map { ($0.id, $0) })
                let membershipChanged = Set(previous.keys) != Set(observed.threads.map(\.id))
                let turnsChanged = observed.threads.contains { previous[$0.id]?.turnID != $0.turnID }
                if membershipChanged || turnsChanged || state.witnesses != target.witnesses {
                    if observed.threads.contains(where: { current in
                        current.needsQuiescence && (previous[current.id]?.needsQuiescence != true || previous[current.id]?.turnID != current.turnID)
                    }) {
                        state.detail = "전환 준비 중 새 작업이 시작되어 완료를 기다립니다."
                        changed(state); return
                    }
                    state.phase = .stopping
                    state.threads = observed.threads.sorted { $0.id < $1.id }
                    state.witnesses = target.witnesses
                    state.continuationHolds = Dictionary(uniqueKeysWithValues: observed.threads.filter { !$0.active }.map { ($0.id, $0.stopToken) })
                    state.waitingThread = nil
                    state.since = now
                    state.detail = "현재 창과 대화 목록을 갱신했습니다. 새 로그인 적용을 이어갑니다."
                    try persist(); return
                }
            }
            if state.phase == .review,!state.restartReserved,state.resumeServerID==nil {
                // A missing acknowledgement is not proof that the interrupt
                // failed. Inspect the exact reserved turns; never send again.
                try validate(observed)
                for (id,turn) in state.reservations {
                    guard let thread=observed.threads.first(where:{$0.id==id}),thread.stopToken==turn,!thread.needsQuiescence else {
                        state.detail="이전 중단 요청의 결과 확인 중입니다. 해당 작업·Goal·백그라운드 작업이 대기 상태가 되면 기존 전환을 이어갑니다. 중단 요청은 반복하지 않습니다."
                        changed(state);return
                    }
                }
                if state.prioritizesInterruption, let blocker = observed.threads.first(where: { !$0.needsQuiescence && $0.blocker != nil })?.blocker {
                    state.detail = "\(blocker)이 남아 서버를 전환하지 않았습니다. 해당 터미널에서 확인해주세요."
                    changed(state); return
                }
                state.waitingThread=nil;state.phase = .stopping;state.since=now
                state.detail="이전 중단 결과를 현재 대화에서 확인했습니다. 기존 전환을 이어서 확인합니다."
                try persist();return
            }
            if state.resumeServerID != nil,[.resuming,.review].contains(state.phase) {
                try await continueInterruptedWork(observed);return
            }
            if state.restartReserved, [.reconnecting,.review].contains(state.phase) {
                guard observed.savedAccount == state.account else {
                    throw AppError.message("전환 중 로그인이 다시 바뀌었습니다. 현재 계정과 연결을 확인해주세요.")
                }
                if observed.serverID != state.serverID, observed.serverAccount == state.account {
                    let verified = try await services.verify(target, state.witnesses, state.threads)
                    state.verified = verified
                    if verified == state.witnesses.count {
                        let fresh = try await observe(target)
                        try Task.checkCancellation()
                        guard fresh.serverID == observed.serverID, fresh.serverAccount == state.account,
                              fresh.savedAccount == state.account else {
                            throw AppError.message("재연결 확인 중 계정·서버·원래 대화 상태가 바뀌었습니다. 전환 명령은 반복하지 않았습니다.")
                        }
                        if state.resumeEnabled==true,!continuations.isEmpty {
                            state.phase = .resuming;state.resumeServerID=fresh.serverID
                            state.resumeReservations=[:];state.resumeResults=[:]
                            state.detail="기존 창 \(verified)개 연결 확인 · 전환으로 중단한 작업 \(continuations.count)개를 이어갑니다."
                        } else {
                            state.phase = .complete
                            state.detail = "새 로그인으로 서버 전환 · 기존 창 \(verified)개 재연결을 확인했습니다. 원래 대기 중이던 대화는 유지합니다."
                        }
                        try persist(); return
                    }
                }
                if state.phase == .review {
                    // A reserved restart is never retransmitted. New server,
                    // account, retained history and original process proof may
                    // still resolve its result without a manual cancellation.
                    changed(state);return
                }
                guard now.timeIntervalSince(state.since) < 120 else {
                    throw AppError.message("서버 전환 뒤 기존 창 \(state.verified)/\(state.witnesses.count)개의 연결만 확인했습니다. Mac에서 나머지 대화를 확인해주세요.")
                }
                state.detail = "새 계정과 기존 대화 재연결 확인 중 · \(state.verified)/\(state.witnesses.count)개"
                changed(state); return
            }
            try validate(observed)
            var continuationHolds=state.continuationHolds ?? [:]
            for thread in observed.threads where !thread.active {continuationHolds[thread.id]=thread.stopToken}
            if continuationHolds != state.continuationHolds {state.continuationHolds=continuationHolds;try persist()}
            if state.prioritizesInterruption {
                let active = observed.threads.filter(\.needsQuiescence)
                let newlyActive = active.filter { state.reservations[$0.id] == nil }.sorted { $0.id < $1.id }
                if !newlyActive.isEmpty {
                    state.since = now
                    state.phase = .waiting
                    let server = state.serverID, interrupt = services.interrupt
                    let started = Date()
                    var iterator = newlyActive.makeIterator()
                    var failure: Error?
                    try await withThrowingTaskGroup(of: (String, Error?).self) { group in
                        @MainActor func scheduleNext() throws {
                            try Task.checkCancellation()
                            guard let thread = iterator.next() else { return }
                            state.reservations[thread.id] = thread.stopToken
                            state.detail = "현재 로그인 서버의 작업 \(state.reservations.count)개에 중단 요청 중"
                            try persist()
                            group.addTask { @MainActor in
                                do {
                                    try await interrupt(target, server, thread.id, thread.stopToken)
                                    return (thread.id, nil)
                                } catch { return (thread.id, error) }
                            }
                        }
                        for _ in 0..<min(4, newlyActive.count) { try scheduleNext() }
                        while let (id, error) = try await group.next() {
                            if error is CodexTransitionNotSent {
                                state.reservations.removeValue(forKey: id)
                                try persist()
                            }
                            if failure == nil { failure = error }
                            try scheduleNext()
                        }
                    }
                    state.since = now.addingTimeInterval(max(0, Date().timeIntervalSince(started)))
                    try persist()
                    if let failure { throw failure }
                    return
                }
                if !active.isEmpty {
                    guard now.timeIntervalSince(state.since) < 30 else {
                        throw AppError.message("30초 안에 작업 중단을 확인하지 못해 서버 전환을 보류했습니다.")
                    }
                    state.detail = "작업 \(active.count)개의 중단 결과를 확인하고 있습니다."
                    changed(state); return
                }
                state.waitingThread = nil
            } else if let waiting = state.waitingThread {
                guard let thread = observed.threads.first(where: { $0.id == waiting }) else {
                    throw AppError.message("중단 중 대화 연결이 바뀌었습니다.")
                }
                guard now.timeIntervalSince(state.since) < 120 else {
                    throw AppError.message("작업의 정상 중단을 확인하지 못했습니다. 다음 작업과 서버 전환은 보류했습니다.")
                }
                if thread.needsQuiescence {
                    state.detail = "현재 작업의 정상 종료를 기다립니다. 다음 대화는 아직 중단하지 않았습니다."
                    changed(state); return
                }
                state.waitingThread = nil; state.phase = .stopping; state.since = now
                state.detail = "작업 대기 확인 · 다음 대화 확인 중"
                try persist(); return
            }
            if let thread = observed.threads.sorted(by: { $0.id < $1.id }).first(where: \.needsQuiescence) {
                let turn=thread.stopToken
                guard !turn.isEmpty, state.reservations[thread.id] == nil else {
                    throw AppError.message("중단 뒤 새 작업이 시작됐거나 실행 차례를 확인하지 못했습니다. 자동 전환을 멈췄습니다.")
                }
                state.waitingThread = thread.id; state.reservations[thread.id] = turn
                state.phase = .waiting; state.since = now
                state.detail = "작업 \(state.reservations.count)/\(state.threads.filter(\.needsQuiescence).count)개 순차 대기 전환 · 정상 종료 확인 중"
                try persist()
                try await services.interrupt(target, state.serverID, thread.id, turn)
                return
            }
            if let blocker = observed.threads.compactMap(\.blocker).first {
                if state.prioritizesInterruption {
                    throw AppError.message("\(blocker)이 남아 서버를 전환하지 않았습니다. 해당 터미널에서 확인해주세요.")
                }
                state.phase = .waiting
                state.detail = "모든 작업 중단 확인 · \(blocker)이 남아 서버 전환을 기다립니다."
                changed(state); return
            }
            // The RPC walk is not an atomic server maintenance lock. A second
            // complete barrier catches changes during the first inspection;
            // the adapter repeats it on its own connection before lifecycle.
            var fresh = try await services.observe(target)
            try Task.checkCancellation(); try validate(fresh)
            guard fresh.threads == observed.threads else {
                throw AppError.message("전환 직전 대화 상태가 바뀌었습니다. 서버를 전환하지 않았습니다.")
            }
            state.restartReserved = true; state.phase = .restarting; state.since = now
            state.detail = "모든 작업 대기 확인 · 공통 서버를 새 로그인으로 전환 중"
            try persist()
            fresh.loginRefreshRequested = state.loginRequestID != nil
            let lifecycleStarted=Date()
            do { try await services.restart(target, fresh) }
            catch let failure as CodexTransitionNotSent {
                state.restartReserved = false
                throw failure
            }
            state.phase = .reconnecting
            state.since=now.addingTimeInterval(max(0,Date().timeIntervalSince(lifecycleStarted)))
            state.detail = "서버 전환 요청 완료 · 원래 창과 대화의 재연결을 확인합니다."
            try persist()
        } catch {
            if state.phase == .complete {
                // A later read-only poll cannot make a completed restart
                // uncertain again or re-arm its already consumed login.
                // The record stays; the reason is reported beside it.
                if !(error is CancellationError) { issue = error.localizedDescription }
                changed(state); return
            }
            if state.phase == .cancelled {
                // A logout or transient inspection failure is not a new login.
                // Keep the cancellation identity and all effect reservations.
                if !(error is CancellationError) { issue = error.localizedDescription }
                changed(state); return
            }
            state.phase = state.held || state.restartReserved || !state.reservations.isEmpty ? .review : .unsupported
            state.detail = error is CancellationError ? "전환 확인이 중단됐습니다. 명령을 반복하지 않고 현재 연결을 확인해주세요." : error.localizedDescription
            // A failed journal write must itself hold automation. In-memory
            // state remains conservative even when the disk cannot be updated.
            try? save(state); changed(state)
        }
    }

    func prioritizeExistingTransition() throws {
        guard !checking, [.stopping, .waiting].contains(state.phase), !state.prioritizesInterruption else { return }
        var next = state
        next.priorityRequested = true
        next.since = Date()
        try save(next)
        state = next
        changed(next)
    }
    public func cancel() throws {
        guard state.canCancel, !checking else { throw AppError.message("진행 중인 서버 전환 결과를 먼저 기다려주세요.") }
        var next = state
        next.phase = .cancelled
        next.detail = "나머지 자동 전환을 중지했습니다. 이미 중단한 작업은 대기 상태로 유지합니다."
        try save(next); state = next; signatures = nil; changed(state)
    }
    func requireReview(_ detail: String) throws {
        state.phase = .review; state.detail = detail
        // The coordinator, published controls and restored journal must agree.
        // A vanished target cannot remain reconnecting behind a review button.
        try persist()
    }
    func targetUnavailable(now:Date=Date()) throws {
        if state.restartReserved,state.phase == .reconnecting,now.timeIntervalSince(state.since)<120 {
            state.detail="서버 재시작 뒤 기존 창의 연결을 기다립니다. 전환 명령은 반복하지 않습니다."
            changed(state);return
        }
        try requireReview("원래 Codex 서버·창을 찾지 못했습니다. 자동 명령을 반복하지 않고 대기합니다.")
    }
    private func persist() throws { try save(state); changed(state) }
    private var continuations:[CodexAccountTransitionThread] {
        state.threads.filter{$0.continuable==true && ($0.active || $0.goal?.status == .active) && state.reservations[$0.id]==$0.stopToken}.sorted{$0.id<$1.id}
    }
    private func continueInterruptedWork(_ observed:CodexAccountTransitionObservation) async throws {
        guard state.resumeEnabled==true,let resume=services.resume,
              observed.savedAccount==state.account,observed.serverAccount==state.account,observed.serverID==state.resumeServerID else {
            throw AppError.message("작업을 이어가기 전 계정·서버 연결이 바뀌었습니다. 요청을 반복하지 않고 대기합니다.")
        }
        var failure: Error?
        let originals = continuations
        let pending = originals.filter { state.resumeReservations?[$0.id] == nil && state.resumeResults?[$0.id] == nil }
        let roots = Set(state.threads.compactMap { $0.subagent?.rootThreadID })
        var originalTarget = operationTarget
        originalTarget.witnesses = state.witnesses
        state.phase = .resuming
        typealias Completion = (String, Result<CodexAccountContinuationResult, Error>)
        try await withThrowingTaskGroup(of: Completion.self) { group in
            var next = 0, running = 0
            var resumingGoals = false
            while next < pending.count || running > 0 {
                while next < pending.count && running < 4 {
                    try Task.checkCancellation()
                    let original = pending[next]
                    // Keep parent/child work in order, and drain Goal changes
                    // before starting plain turns (and vice versa).
                    let isolated = original.subagent != nil || roots.contains(original.id)
                    let goal = original.goal?.status == .active
                    if running > 0 && (isolated || goal != resumingGoals) { break }
                    let receipt = UUID().uuidString
                    state.resumeReservations = (state.resumeReservations ?? [:]).merging([original.id:receipt]) { _, new in new }
                    state.detail = "전환으로 중단한 작업 이어가기 · \(state.resumeResults?.count ?? 0)/\(originals.count)개"
                    try persist()
                    group.addTask { @MainActor [originalTarget] in
                        do { return (original.id, .success(try await resume(originalTarget, observed, original, receipt))) }
                        catch { return (original.id, .failure(error)) }
                    }
                    running += 1
                    next += 1
                    resumingGoals = goal
                    if isolated { break }
                }
                guard let (id, outcome) = try await group.next() else { break }
                running -= 1
                switch outcome {
                case .success(let result):
                    state.resumeResults = (state.resumeResults ?? [:]).merging([id:result]) { _, new in new }
                case .failure(let error):
                    if let unsent = error as? CodexTransitionNotSent,
                       let rejection = unsent.cause as? CodexControlRPCError, rejection.isTurnHistoryRejection {
                        // Do not re-arm a rejected history read on every poll.
                        state.resumeResults = (state.resumeResults ?? [:]).merging([id: .skipped]) { _, new in new }
                        state.unavailableHistoryCount = (state.unavailableHistoryCount ?? 0) + 1
                    } else {
                        if error is CodexTransitionNotSent { state.resumeReservations?.removeValue(forKey: id) }
                        failure = failure ?? error
                    }
                }
                state.detail = "전환으로 중단한 작업 이어가기 · \(state.resumeResults?.count ?? 0)/\(originals.count)개"
                try persist()
            }
        }
        let results = state.resumeResults ?? [:]
        if originals.contains(where: { results[$0.id] == nil && state.resumeReservations?[$0.id] == nil }) {
            state.phase = .resuming
            state.detail = "기존 창 \(state.verified)개 재연결 완료 · 아직 보내지 않은 작업 재개를 다시 확인합니다. " + (failure?.localizedDescription ?? "")
            try persist()
            return
        }
        // The account and the original clients have already been verified. A lost work
        // acknowledgement must neither replay that turn nor keep the entire home on hold.
        state.phase = .complete
        let resumed = results.values.filter { $0 != .skipped }.count, skipped = results.count - resumed
        let unresolved = originals.count - results.count
        state.detail = "새 로그인으로 기존 창 \(state.verified)개 연결 · 중단 작업 \(resumed)개 이어가기 완료"
        let unavailable = min(skipped, state.unavailableHistoryCount ?? 0)
        if skipped > unavailable { state.detail += " · 상태가 바뀐 작업 \(skipped - unavailable)개 유지" }
        if unavailable > 0 { state.detail += " · 기록을 확인할 수 없어 작업 \(unavailable)개는 재개하지 않았습니다. 해당 대화에서 확인해주세요." }
        if unresolved > 0 { state.detail += " · 작업 \(unresolved)개는 재개 응답을 확인하지 못했습니다. 해당 대화에서 확인해주세요." }
        try persist()
    }
    private func validate(_ observed: CodexAccountTransitionObservation) throws {
        guard observed.savedAccount == state.account, observed.serverID == state.serverID, observed.serverAccount == state.originalAccount,
              Set(observed.threads.map(\.id)) == Set(state.threads.map(\.id)),
              observed.threads.count == state.threads.count else {
            throw AppError.message("로그인·서버·대화 목록이 전환 준비 중 바뀌었습니다. 현재 연결을 확인해주세요.")
        }
        for thread in observed.threads {
            guard thread.turnID == state.threads.first(where: { $0.id == thread.id })?.turnID else {
                throw AppError.message("중단 중 새 작업이 시작됐습니다. 새 작업을 임의로 중단하지 않았습니다.")
            }
        }
    }
}
