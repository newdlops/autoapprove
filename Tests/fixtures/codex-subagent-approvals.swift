import Foundation
@testable import AutoApproveCore

@main struct Check {
    @MainActor static func main() async throws {
        let home = CommandLine.arguments[1], root = CommandLine.arguments[2]
        let uncertain = CommandLine.arguments.contains("--uncertain")
        let target = CodexReplyTarget(executable: "", home: home, threadID: root)
        let child = "00000000-0000-4000-8000-000000000002"
        let other = "00000000-0000-4000-8000-000000000003"
        let rows: [JSONObject] = [
            ["id": root, "cwd": "/fixture", "status": ["type": "active"]],
            ["id": child, "parentThreadId": root, "cwd": "/fixture", "status": ["type": "active"]],
            ["id": other, "parentThreadId": other, "cwd": "/fixture", "status": ["type": "active"]]
        ]
        precondition(Set(CodexSubagentApprovals.ownedThreads(root: root, rows: rows).keys) == Set([root, child]))
        var idleRows = rows
        idleRows[0]["status"] = ["type": "idle"]
        idleRows[1]["status"] = ["type": "idle"]
        let idleActivity = try CodexSubagentApprovals.activity(root: root, rows: idleRows)
        precondition(idleActivity.phase == .idle && idleActivity.children.count == 1 && idleActivity.children[0].phase == .idle)
        idleRows[0]["status"] = ["type": "active"]
        let parentWorking = try CodexSubagentApprovals.activity(root: root, rows: idleRows)
        precondition(parentWorking.phase == .working && parentWorking.children[0].phase == .idle)
        idleRows[1]["status"] = ["type": "systemError"]
        idleRows[0]["status"] = ["type": "idle"]
        let unknownActivity = try CodexSubagentApprovals.activity(root: root, rows: idleRows)
        precondition(unknownActivity.phase == .unknown)
        idleRows[1]["status"] = ["type":"notLoaded"]
        let unloaded = try CodexSubagentApprovals.activity(root: root, rows: idleRows)
        precondition(unloaded.children.first?.phase == .unknown && unloaded.summary.contains("서버에 로드되지 않음 1개"))
        idleRows[0]["status"] = ["type":"systemError"]
        precondition(CodexSubagentApprovals.rootConversations(rows:idleRows,cwd:"/fixture").map(\.id)==[root])
        idleRows[0]["status"] = ["type":"notLoaded"]
        precondition(CodexSubagentApprovals.rootConversations(rows:idleRows,cwd:"/fixture").isEmpty)
        let mode=URL(fileURLWithPath:home).appendingPathComponent("activity-mode")
        try Data("parent-error".utf8).write(to:mode)
        let failedParentObservations=Counter()
        let noEffects=try await CodexSubagentApprovals.poll(target:target,cwd:"/fixture",
            observed:{activity in
                precondition(activity.parent.phase == .unknown && activity.children.count==1)
                await failedParentObservations.add()
            },authorize:{_ in fatalError("Failed parent cannot authorize approvals")},
            completed:{_,_ in fatalError("Status refresh cannot send responses")})
        let observedFailedParent=await failedParentObservations.value
        precondition(observedFailedParent==1 && noEffects.responded==0 && noEffects.review==0)
        try FileManager.default.removeItem(at:mode)
        let readOnly = Counter()
        _ = try await CodexSubagentApprovals.poll(target: target, cwd: "/fixture", approvalsEnabled: false,
            guardPaths: { fatalError("Status refresh should not snapshot the engine's session table") },
            observed: { activity in
                precondition(activity.children.count == 1 && activity.children[0].phase == .approval)
                await readOnly.add()
            }, authorize: { _ in fatalError("Read-only status must never approve") },
            completed: { _, _ in fatalError("Read-only status must never respond") })
        let observations = await readOnly.value
        precondition(observations == 1)
        let safety: JSONObject = ["id": "protected", "method": "item/commandExecution/requestApproval", "params": ["threadId": child, "turnId": "turn", "itemId": "command", "cwd": "/fixture", "command": "sudo launchctl bootstrap system /Library/LaunchDaemons/fixture.plist", "availableDecisions": ["accept", "cancel"]]]
        precondition(CodexServerApproval.parse(safety, threads: [child: rows[1]]) == nil)
        var removal = safety, params = safety["params"] as! JSONObject
        params["command"] = "rm /System/Library/fixture.txt"
        removal["params"] = params
        precondition(CodexServerApproval.parse(removal, threads: [child: rows[1]])?.result["decision"] as? String == "cancel")
        var childRow = rows[1]
        childRow["cwd"] = "/fixture/known-active-child"
        let activity = try CodexSubagentApprovals.activity(root: root, rows: [rows[0], childRow], loaded: [root, child])
        precondition(activity.liveDirectories.contains("/fixture/known-active-child"))
        let archived = try JSONEncoder().encode(activity)
        precondition(!String(decoding: archived, as: UTF8.self).contains("/fixture/known-active-child"))
        let disconnected = try CodexSubagentApprovals.activity(root: root, rows: [rows[0], childRow], loaded: [root])
        precondition(!disconnected.liveDirectories.contains("/fixture/known-active-child"))
        // A command's own cwd cannot hide another thread's live worktree.
        params["cwd"] = "/fixture/trees"
        params["command"] = "rm -rf active"
        removal["params"] = params
        let peerDirectory = "/fixture/trees/active"
        var observedGuard: SystemCommandRisk?
        let blockedPeer = CodexServerApproval.parse(removal, threads: [child: rows[1]], liveDirectories: [peerDirectory]) { risk, _ in
            observedGuard = risk
        }
        precondition(blockedPeer == nil && observedGuard?.rule == .workdir && observedGuard?.target == peerDirectory)
        let initial = CodexServerApproval.parse(removal, threads: [child: rows[1]])
        let joined = GuardPaths.current.withSessionDirectories(requesting: "/fixture", live: [peerDirectory])
        precondition(initial != nil && initial?.unchangedDeletionRisk(in: joined) == false)
        let fileRequest: JSONObject = ["id": "patch", "method": "item/fileChange/requestApproval",
            "params": ["threadId": child, "turnId": "turn", "itemId": "patch"]]
        for (kind, path, expected) in [("delete", "/System/fixture.txt", "decline"), ("delete", "/fixture/file.txt", "accept"), ("update", "/fixture/file.txt", "accept")] {
            let fileItem: JSONObject = ["id": "patch", "type": "fileChange", "status": "inProgress",
                "changes": [["path": path, "kind": ["type": kind]]]]
            let parsed = CodexServerApproval.parse(fileRequest, threads: [child: rows[1]], fileItem: fileItem)
            precondition(parsed?.result["decision"] as? String == expected)
        }
        for key in ["subAgent", "subagent"] {
            let row: JSONObject = ["parentThreadId": root, "source": [key: ["thread_spawn": ["parent_thread_id": root, "agent_path": "/root/worker"]]]]
            precondition(CodexSubagentApprovals.taskPath(row) == "/root/worker")
            var mismatch = row; mismatch["parentThreadId"] = other
            precondition(CodexSubagentApprovals.taskPath(mismatch) == nil)
        }
        let children = try CodexSubagentApprovals.children(target: target, cwd: "/fixture")
        precondition(children.count == 1 && children[0].id == child && children[0].title == "/root/worker")
        if !uncertain {
        let authorized = Counter(), confirmed = Counter()
        let count = try await Task.detached {
            try await CodexSubagentApprovals.poll(target: target, cwd: "/fixture", authorize: { approval in
                precondition(approval.threadID == child)
                precondition(approval.summary.contains("worker"))
                await authorized.add(); return true
            }, completed: { approval, acknowledged in
                precondition(acknowledged)
                await confirmed.add()
            })
        }.value
        precondition(count.responded == 2 && count.review == 5)
        let a = await authorized.value, c = await confirmed.value
        precondition(a == 2 && c == 2)
        }

        let paths = AppPaths(directory: URL(fileURLWithPath: home).appendingPathComponent(uncertain ? "engine-uncertain" : "engine"))
        let record = ProcessDiscovery.parse("92001 1 ttys891 92001 92001 Mon Sep 21 09:00:00 2026 /usr/local/bin/codex")[0]
        var session = AgentSession(id: record.key, agent: .codex, pid: record.pid, started: record.started, tty: "/dev/" + record.tty, cwd: "/fixture", terminal: .iterm)
        session.channel = .itermScreen
        let transport = CodexReplyTransport(prepare: { _, _ in target }, send: { _, _ in fatalError("No user message") },
            prepareMessage: { _ in target }, queueHome: { _ in target }, prepareQueue: { _, _ in target })
        let screenProbe=ScreenProbe()
        let screenAdapter=ScreenHostAdapter(screens:{_ in .init(screens:[])},approve:{target,_,_ in screenProbe.record(target.tty);return .sent},reveal:{_ in nil})
        let engine = try ApprovalEngine(paths: paths, questionTransport: transport, processReader: { [record] },screenAdapters:[.iterm:screenAdapter])
        engine.updateDiscovery([session], records: [record])
        try engine.setPaused(true)
        try engine.setAutomatic(session.id, enabled: true)
        try Data("parent-error".utf8).write(to:mode)
        try await engine.connectCurrentCodexApprovals(sessionID: session.id)
        try await Task.sleep(for: .milliseconds(200))
        precondition(engine.snapshot.sessions[0].codexApprovalBinding?.threadID==root)
        precondition(engine.snapshot.sessions[0].codexActivity?.children.count==1)
        precondition(engine.snapshot.sessions[0].codexActivity?.parent.phase == .unknown)
        try FileManager.default.removeItem(at:mode)
        _ = try await engine.codexApprovalSubagents(sessionID:session.id)
        precondition(engine.snapshot.sessions[0].codexActivity?.children.first?.phase == .approval)
        precondition(engine.snapshot.sessions[0].phase == .approval)
        let before = engine.snapshot.events.filter { $0.source == "Codex 부모·서브에이전트" }.count
        try await Task.sleep(for: .milliseconds(200))
        precondition(engine.snapshot.events.filter { $0.source == "Codex 부모·서브에이전트" }.count == before)
        let modeFile = URL(fileURLWithPath: home).appendingPathComponent("activity-mode")
        for (mode, parentPhase, childPhase, phase) in [("all-idle", SessionPhase.idle, SessionPhase.idle, SessionPhase.idle),
            ("parent-working", .working, .idle, .working), ("child-working", .idle, .working, .working)] {
            try Data(mode.utf8).write(to: modeFile)
            _ = try await engine.codexApprovalSubagents(sessionID: session.id)
            precondition(engine.snapshot.sessions[0].codexActivity?.parent.phase == parentPhase)
            precondition(engine.snapshot.sessions[0].codexActivity?.children.first?.phase == childPhase)
            precondition(engine.snapshot.sessions[0].phase == phase)
        }
        try engine.setAutomatic(session.id, enabled: false)
        try Data("all-idle".utf8).write(to: modeFile)
        try engine.setPaused(false)
        for _ in 0..<60 {
            if engine.snapshot.sessions[0].phase == .idle { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(engine.snapshot.sessions[0].phase == .idle)
        try Data("error".utf8).write(to: modeFile)
        for _ in 0..<60 {
            if engine.snapshot.sessions[0].codexActivity == nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(engine.snapshot.sessions[0].phase == .unknown && engine.snapshot.sessions[0].codexActivity == nil)
        try FileManager.default.removeItem(at: modeFile)
        try engine.setAutomatic(session.id, enabled: true)
        for _ in 0..<80 {
            if engine.snapshot.events.contains(where: { $0.outcome == "서버 승인 확인" }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(engine.snapshot.events.contains(where: { $0.outcome == "서버 승인 확인" }))
        try await Task.sleep(for: .seconds(4))
        let attempts = engine.snapshot.events.filter { $0.outcome == "서버 승인 응답 시도 · 결과 미확인" }.count
        precondition(attempts == 2)
        let guardEvents = engine.snapshot.events.filter { $0.guardDecision != nil }
        precondition(guardEvents.count == 2 && guardEvents.allSatisfy { $0.guardDecision?.rule == .privileged })
        let encodedGuards = try JSONEncoder().encode(guardEvents)
        precondition(!String(decoding: encodedGuards, as: UTF8.self).contains("private-audit-fixture"))
        if uncertain { precondition(engine.snapshot.events.contains { $0.outcome == "서버 응답 결과 미확인 · 중복 전송하지 않음" }) }
        if !uncertain {
            let raw="Would you like to make the following edits?\n\nDestination: /fixture/source.swift\n\n› 1. Yes, proceed (y)\n  2. No (esc)\n\nPress enter to confirm or esc to cancel"
            engine.receiveScreen(sessionID:session.id,raw:raw,generation:"fixture-screen")
            for _ in 0..<80 {if screenProbe.count>0 {break};try await Task.sleep(for:.milliseconds(50))}
            precondition(screenProbe.count==1 && screenProbe.tty==session.tty,"Visible file edit must use the original screen once while the server poll is active")
            engine.receiveScreen(sessionID:session.id,raw:raw,generation:"fixture-screen")
            try await Task.sleep(for:.milliseconds(200));precondition(screenProbe.count==1,"The repeated screen must not replay the file edit")
        }
        try await engine.connectCodexApprovals(sessionID: session.id, threadID: nil)
        precondition(engine.snapshot.sessions[0].codexApprovalBinding == nil && engine.snapshot.sessions[0].codexActivity == nil)
        engine.stop()
        print("PASS: hidden child RPCs, exact ancestry, human/unrelated/resolved rejection, pause, resume, replay deduplication and disconnect")
    }
}
actor Counter { var value = 0; func add() { value += 1 } }
final class ScreenProbe:@unchecked Sendable {
    private let lock=NSLock();private var values:[String]=[]
    func record(_ tty:String) {lock.lock();defer{lock.unlock()};values.append(tty)}
    var count:Int {lock.lock();defer{lock.unlock()};return values.count}
    var tty:String? {lock.lock();defer{lock.unlock()};return values.first}
}
