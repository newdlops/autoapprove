import Foundation
import Darwin
#if DEBUG
@testable import AutoApproveCore
#else
import AutoApproveCore
#endif

private let parentRecords = ProcessDiscovery.parse("""
1 0 ?? 1 0 Sat Sep 19 16:00:00 2026 /sbin/launchd
10 1 ?? 10 0 Sat Sep 19 16:00:01 2026 /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal
11 10 ttys032 11 12 Sat Sep 19 16:00:02 2026 /bin/zsh
12 11 ttys032 12 12 Sat Sep 19 16:38:43 2026 claude
13 10 ttys033 13 14 Sat Sep 19 16:00:04 2026 /bin/zsh
14 13 ttys033 14 14 Sat Sep 19 16:00:05 2026 claude
20 1 ?? 20 0 Sat Sep 19 16:55:10 2026 /Users/test/.local/share/claude/ClaudeCode.app/Contents/MacOS/claude
21 20 ttys037 21 21 Sat Sep 19 16:55:12 2026 claude
22 20 ttys038 22 22 Sat Sep 19 16:55:13 2026 claude
""")
private let parentSessions = ProcessDiscovery.sessions(parentRecords)
private func fixtureSession(_ pid: Int32) -> AgentSession { parentSessions.first { $0.pid == pid }! }
private let mainID = fixtureSession(12).id
private let childID = fixtureSession(21).id
private let secondChildID = fixtureSession(22).id
private let parentRegistrations: [ClaudeSessionRegistration] = [
    .init(processID: mainID, kind: "interactive", parkedJobID: "ca35b27f"),
    .init(processID: childID, kind: "bg", jobID: "ca35b27f")
]
private let permissionQuestion: JSONObject = ["questions": [["header": "확인", "multiSelect": false,
    "question": "이 작업을 허용할까요?", "options": [["label": "거부"], ["label": "항상 허용"], ["label": "허용"]]]]]
private let manualQuestion: JSONObject = ["questions": [["question": "어느 환경을 검토할까요?",
    "options": [["label": "개발"], ["label": "운영"]]]]]
private func childPayload(_ pid: Int32 = 21, event: String = "PreToolUse", id: String = UUID().uuidString, manual: Bool = false) -> JSONObject {
    let session = fixtureSession(pid)
    return ["hook_event_name": event, "agentPID": pid, "agentStarted": session.started, "tty": session.tty,
        "cwd": "/tmp/same-project", "session_id": "provider-\(pid)", "requestID": id, "tool_use_id": id,
        "tool_name": "AskUserQuestion", "tool_input": manual ? manualQuestion : permissionQuestion]
}
@MainActor private func groupEngine(_ paths: AppPaths) throws -> ApprovalEngine {
    try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in parentRegistrations }, processReader: { parentRecords })
}

extension ApprovalTests {
    func testClaudeRestoresWaitingBackgroundWithoutAHook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-claude-recovery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root), engine = try groupEngine(paths)
        let store = try AuditStore(path: paths.database)
        try store.set("automatic:\(mainID)", "true")
        var registrations = parentRegistrations
        let date = Date().addingTimeInterval(-60)
        let summary = QuestionDetector.hookSummary(tool: "AskUserQuestion", input: permissionQuestion)
        registrations[1].activity = .init(providerID: "provider-21", status: "waiting", waitingFor: "input needed", changedAt: date, questionSummary: summary)
        engine.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: registrations)
        var main = engine.snapshot.sessions.first { $0.id == mainID }!
        try expectEqual(main.phase, .input)
        try expectEqual(main.backgroundChildren.first?.pendingSummary, summary)
        try expectEqual(AttentionRequest.candidates(main, paused: false).count, 1)
        try expect(main.automatic)
        try expect(main.activityDetail?.contains("이번 요청은 터미널에서") == true)
        try expect(engine.snapshot.events.isEmpty, "Restoring metadata must not fabricate a reply")
        try await Task.sleep(nanoseconds: 900_000_000); engine.refreshNotices()
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.unreadNoticeCount, 1)
        try engine.markNotificationsRead(mainID)
        let restarted = try groupEngine(paths)
        restarted.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: registrations)
        try expectEqual(restarted.snapshot.sessions.first { $0.id == mainID }?.phase, .input)
        try expectEqual(restarted.snapshot.sessions.first { $0.id == mainID }?.unreadNoticeCount, 0)
        // A fresh supported hook still answers through the actual child and parent's ON policy.
        try expect(!engine.handleHook(childPayload(id: "next-question")).isEmpty)
        engine.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: registrations)
        main = engine.snapshot.sessions.first { $0.id == mainID }!
        try expectEqual(main.backgroundChildren.first?.phase, .working)
        try expect(main.backgroundChildren.first?.pendingSummary == nil, "An old waiting snapshot cannot reopen an answered hook")
        try expectEqual(engine.snapshot.events.first?.answer, "허용")
        _ = engine.handleHook(childPayload(id: "fresh-manual", manual: true))
        registrations[1].activity?.changedAt = Date()
        registrations[1].activity?.questionSummary = nil
        engine.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: registrations)
        let fresh = engine.snapshot.sessions.first { $0.id == mainID }!.backgroundChildren.first!
        try expectEqual(fresh.pendingSummary, QuestionDetector.hookSummary(tool: "AskUserQuestion", input: manualQuestion))
        try expectEqual(fresh.pendingRequestID, "hook:provider-21:fresh-manual", "A later waiting status must not duplicate the hook's question")
        try expect(fresh.activityDetail?.contains("복원") != true)
        registrations[1].activity?.questionSummary = summary
        engine.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: registrations)
        let replaced = engine.snapshot.sessions.first { $0.id == mainID }!.backgroundChildren.first!
        try expectEqual(replaced.pendingSummary, summary, "A different current question must still be recovered when its hook was missed")
        try expect(replaced.pendingRequestID?.hasPrefix("claude-state:") == true)
    }

    func testClaudeRecoveredWaitingTransitionsAndUnavailableMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-claude-state-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try groupEngine(AppPaths(directory: root))
        var registrations = parentRegistrations
        func update(_ status: String, _ waiting: String? = nil) {
            registrations[1].activity = .init(providerID: "provider-21", status: status, waitingFor: waiting, changedAt: Date())
            engine.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: registrations)
        }
        update("waiting", "permission prompt")
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.phase, .approval)
        try expectEqual(AttentionRequest.candidates(engine.snapshot.sessions.first { $0.id == mainID }!, paused: false).count, 1)
        update("busy")
        try expectNil(engine.snapshot.sessions.first { $0.id == mainID }?.backgroundChildren.first?.pendingSummary)
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.phase, .working)
        update("idle")
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.phase, .idle)
        update("waiting", "dialog open")
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.phase, .input)
        engine.updateDiscovery(parentSessions, records: parentRecords, claudeRegistrations: parentRegistrations)
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.phase, .unknown)
        try expectNil(engine.snapshot.sessions.first { $0.id == mainID }?.backgroundChildren.first?.pendingSummary)
        update("waiting", "input needed")
        engine.updateDiscovery(parentSessions.filter { $0.id != childID }, records: parentRecords.filter { $0.pid != 21 }, claudeRegistrations: registrations)
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.backgroundChildren.count, 0)
        try expect(engine.snapshot.events.isEmpty)
    }

    func testClaudeRegistryPathsKeepFreshMetadataAndRejectNonfiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-registry-path-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("설정 % # ? e\u{301}.json", isDirectory: true)
        let sessions = directory.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let utc = DateFormatter(); utc.locale = Locale(identifier: "en_US_POSIX"); utc.dateFormat = "EEE MMM d HH:mm:ss yyyy"; utc.timeZone = TimeZone(secondsFromGMT: 0)
        let local = DateFormatter(); local.locale = utc.locale; local.dateFormat = utc.dateFormat
        local.timeZone = ProcessInfo.processInfo.environment["TZ"].flatMap(TimeZone.init(identifier:)) ?? .current
        let start = Date(timeIntervalSince1970: 1_792_000_000), changed = start.addingTimeInterval(30)
        let process = ProcessDiscovery.parse("900000 1 ttys901 900000 900000 \(local.string(from: start)) claude")[0]
        let file = sessions.appendingPathComponent("900000.json", isDirectory: false)
        var row: JSONObject = ["pid": 900000, "pidDomain": "darwin", "procStart": utc.string(from: start), "kind": "interactive", "sessionId": "fixture-path", "status": "idle", "statusUpdatedAt": changed.timeIntervalSince1970 * 1000, "name": "fixture-peer"]
        func read() -> [ClaudeSessionRegistration] { ClaudeSessionRegistry.read(records: [process], directory: directory) }
        try expect(read().isEmpty)
        try JSONSerialization.data(withJSONObject: row).write(to: file, options: .atomic)
        try expectEqual(read().first?.activity?.status, "idle")
        try expectEqual(read().first?.peerName, "fixture-peer")
        row["name"] = "bad\nname"
        row["status"] = "busy"
        try JSONSerialization.data(withJSONObject: row).write(to: file, options: .atomic)
        try expectEqual(read().first?.activity?.status, "busy", "Atomic replacement must invalidate a warm registration")
        try expectNil(read().first?.peerName)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try expect(read().isEmpty, "A directory named like metadata is never a registration")
        try FileManager.default.removeItem(at: file)
        let target = root.appendingPathComponent("metadata-target.json", isDirectory: false)
        row["status"] = "idle"
        try JSONSerialization.data(withJSONObject: row).write(to: target, options: .atomic)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        try expectEqual(read().first?.activity?.status, "idle", "Preserve existing regular-file symlink semantics")
        row["pid"] = 900001
        try JSONSerialization.data(withJSONObject: row).write(to: target, options: .atomic)
        try expect(read().isEmpty, "A rewritten symlink target still verifies current process identity")
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try expect(read().isEmpty, "A symlink to a directory cannot reuse a cached registration")
        try FileManager.default.removeItem(at: target)
        try expect(read().isEmpty, "Missing targets cannot reuse cached metadata")
#if DEBUG
        row["pid"] = 900000; row["sessionId"] = "first-session"
        try JSONSerialization.data(withJSONObject: row).write(to: target, options: .atomic)
        var rewritten = row; rewritten["sessionId"] = "new-session"
        let replacement = try JSONSerialization.data(withJSONObject: rewritten)
        var reads = 0
        let stable = ClaudeSessionRegistry.read(records: [process], directory: directory, readFile: { url in
            reads += 1
            let bytes = try Data(contentsOf: url)
            if reads == 1 { try replacement.write(to: url, options: .atomic) }
            return bytes
        })
        try expectEqual(reads, 2, "A replaced file must be read again")
        try expectEqual(stable.first?.conversationID, "new-session", "Never return the pre-replacement ID")
        rewritten["sessionId"] = "after-partial"
        try JSONSerialization.data(withJSONObject: rewritten).write(to: file, options: .atomic)
        reads = 0
        let partial = ClaudeSessionRegistry.read(records: [process], directory: directory, readFile: { url in
            reads += 1
            if reads == 1 { return Data("{".utf8) }
            return try Data(contentsOf: url)
        })
        try expectEqual(reads, 2)
        try expectEqual(partial.first?.conversationID, "after-partial", "A transient partial read cannot poison the cache")
        rewritten["pid"] = 900001
        try JSONSerialization.data(withJSONObject: rewritten).write(to: file, options: .atomic)
        var malformedReads = 0
        func invalidRegistration() -> [ClaudeSessionRegistration] {
            ClaudeSessionRegistry.read(records: [process], directory: directory, readFile: { url in
                malformedReads += 1
                return try Data(contentsOf: url)
            })
        }
        try expect(invalidRegistration().isEmpty && invalidRegistration().isEmpty, "Stable invalid PID remains unverified")
        try expectEqual(malformedReads, 1, "Repeating an invalid registration must reuse its file identity")
        rewritten["pid"] = process.pid
        try JSONSerialization.data(withJSONObject: rewritten).write(to: file, options: .atomic)
        try expectEqual(invalidRegistration().first?.conversationID, "after-partial")
        try expectEqual(malformedReads, 2, "Replacement must invalidate the failed registration")
#endif
    }

    func testClaudeRegistryBatchTimezonesAndMalformedSiblings() throws {
        let root = URL(fileURLWithPath:"/private/tmp/aa-registry-dates-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let previous = getenv("TZ").map { String(cString:$0) }
        defer { if let previous { setenv("TZ",previous,1) } else { unsetenv("TZ") } }
        let utc = DateFormatter(); utc.locale = Locale(identifier:"en_US_POSIX")
        utc.dateFormat = "EEE MMM d HH:mm:ss yyyy"; utc.timeZone = TimeZone(secondsFromGMT:0)
        let starts = ["Sun Mar 9 06:59:59 2025","Sun Mar 9 07:00:00 2025",
            "Sun Nov 2 05:59:59 2025","Sun Nov 2 06:00:00 2025"]
        for zone in ["UTC","Asia/Seoul","America/New_York","Pacific/Chatham"] {
            setenv("TZ",zone,1)
            let directory = root.appendingPathComponent(zone.replacingOccurrences(of:"/",with:"-"))
            try FileManager.default.createDirectory(at:directory.appendingPathComponent("sessions"),withIntermediateDirectories:true)
            let local = DateFormatter(); local.locale = utc.locale; local.dateFormat = utc.dateFormat
            local.timeZone = TimeZone(identifier:zone)
            let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            let basic = ISO8601DateFormatter()
            var records: [ProcessRecord] = [], expectedDates: [Date] = []
            var firstState: JSONObject = [:]
            for (index,start) in starts.enumerated() {
                let date = utc.date(from:start)!, changed = utc.date(from:start)!.addingTimeInterval(30)
                let pid = 7000+index, job = "fixture-\(index)"
                let process = ProcessDiscovery.parse("\(pid) 1 ttys901 \(pid) \(pid) \(local.string(from:date)) /fixture/claude")[0]
                records.append(process); expectedDates.append(changed)
                let row: JSONObject = ["pid":pid,"pidDomain":"darwin","procStart":start,"kind":"bg","jobId":job,
                    "sessionId":"fixture-session-\(index)","status":"waiting","waitingFor":"input needed","statusUpdatedAt":changed.timeIntervalSince1970*1000]
                try JSONSerialization.data(withJSONObject:row).write(to:directory.appendingPathComponent("sessions/\(pid).json"))
                let jobDirectory = directory.appendingPathComponent("jobs/"+job)
                try FileManager.default.createDirectory(at:jobDirectory,withIntermediateDirectories:true)
                let block: JSONObject = ["questions":[["question":"Fixture question","options":[["label":"A"],["label":"B"]]]]]
                let state: JSONObject = ["daemonShort":job,"backend":"daemon","state":"working","tempo":"blocked",
                    "resumeSessionId":"fixture-session-\(index)","updatedAt":index.isMultiple(of:2) ? fractional.string(from:changed) : basic.string(from:changed),"block":block]
                try JSONSerialization.data(withJSONObject:state).write(to:jobDirectory.appendingPathComponent("state.json"))
                if index == 0 { firstState = state }
            }
            var bad = records[0]; bad.pid = 6999
            let malformed: JSONObject = ["pid":6999,"pidDomain":"darwin","procStart":"invalid date","kind":"interactive"]
            try JSONSerialization.data(withJSONObject:malformed).write(to:directory.appendingPathComponent("sessions/6999.json"))
            records.insert(bad,at:0)
            let values = ClaudeSessionRegistry.read(records:records,directory:directory)
            try expectEqual(values.count,4,"A malformed first date cannot poison valid siblings in \(zone)")
            for (index,value) in values.enumerated() {
                try expectEqual(value.processID,records[index+1].key)
                try expectEqual(value.activity?.changedAt,expectedDates[index])
                try expect(value.activity?.questionSummary?.contains("Fixture question") == true)
            }
            firstState["updatedAt"] = "invalid timestamp"
            try JSONSerialization.data(withJSONObject:firstState).write(to:directory.appendingPathComponent("jobs/fixture-0/state.json"))
            let changed = ClaudeSessionRegistry.read(records:records,directory:directory)
            try expectEqual(changed.count,4); try expectNil(changed[0].activity?.questionSummary)
            try expect(changed.dropFirst().allSatisfy {$0.activity?.questionSummary?.contains("Fixture question") == true},"Fresh malformed job metadata cannot reuse a prior summary or poison sibling dates")
        }
    }

    func testClaudeRecoveryMetadataIdentityAndStaleness() throws {
        let process = parentRecords.first { $0.pid == 21 }!
        let changed = Date().addingTimeInterval(-60)
        let registry: JSONObject = ["pid": 21, "pidDomain": "darwin", "procStart": "Sat Sep 19 07:55:12 2026",
            "kind": "bg", "jobId": "ca35b27f", "sessionId": "provider-21", "status": "waiting", "waitingFor": "input needed",
            "statusUpdatedAt": changed.timeIntervalSince1970 * 1000]
        let decoded = ClaudeSessionRegistry.decode(try JSONSerialization.data(withJSONObject: registry), process: process, processTimeZone: TimeZone(identifier: "Asia/Seoul")!)!
        try expectEqual(decoded.activity?.status, "waiting")
        let activity = decoded.activity!
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let valid: JSONObject = ["daemonShort": "ca35b27f", "backend": "daemon", "state": "working", "tempo": "blocked",
            "sessionId": "job-conversation", "resumeSessionId": "provider-21", "updatedAt": formatter.string(from: changed.addingTimeInterval(1)), "block": permissionQuestion]
        func summary(_ json: JSONObject) throws -> String? {
            ClaudeSessionRegistry.questionSummary(try JSONSerialization.data(withJSONObject: json), jobID: "ca35b27f", activity: activity)
        }
        try expectEqual(try summary(valid), QuestionDetector.hookSummary(tool: "AskUserQuestion", input: permissionQuestion))
        for (key, value) in [("daemonShort", "another-job"), ("resumeSessionId", "another-conversation"), ("state", "done"),
                             ("tempo", "flowing"), ("backend", "peer"), ("updatedAt", formatter.string(from: changed.addingTimeInterval(-1)))] {
            var invalid = valid; invalid[key] = value
            try expect(try summary(invalid) == nil, "Reject mismatched or stale \(key)")
        }
        var invalid = valid; invalid["block"] = ["questions": [["question": "incomplete", "options": [["label": ""]]]]]
        try expectNil(try summary(invalid))
        var invalidRegistry = registry; invalidRegistry["statusUpdatedAt"] = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
        let future = ClaudeSessionRegistry.decode(try JSONSerialization.data(withJSONObject: invalidRegistry), process: process, processTimeZone: TimeZone(identifier: "Asia/Seoul")!)
        try expectNotNil(future, "Bad activity must not discard a valid parent relationship")
        try expectNil(future?.activity)
        // Exercise the actual bounded filesystem reader, including degraded question metadata.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-claude-registry-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("jobs/ca35b27f"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: registry).write(to: directory.appendingPathComponent("sessions/21.json"))
        try JSONSerialization.data(withJSONObject: valid).write(to: directory.appendingPathComponent("jobs/ca35b27f/state.json"))
        // Convert fixture ps lstart to the host zone, just as ProcessDiscovery does.
        var localProcess = process
        let psFormatter = DateFormatter(); psFormatter.locale = Locale(identifier: "en_US_POSIX"); psFormatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        psFormatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        let started = psFormatter.date(from: process.started)!
        psFormatter.timeZone = ProcessInfo.processInfo.environment["TZ"].flatMap(TimeZone.init(identifier:)) ?? .current
        localProcess.started = psFormatter.string(from: started)
        try expect(ClaudeSessionRegistry.read(records: [localProcess], directory: directory).first?.activity?.questionSummary?.contains("항상 허용") == true)
        try Data("invalid".utf8).write(to: directory.appendingPathComponent("jobs/ca35b27f/state.json"))
        let fallback = ClaudeSessionRegistry.read(records: [localProcess], directory: directory).first
        try expectEqual(fallback?.activity?.status, "waiting")
        try expectNil(fallback?.activity?.questionSummary)
    }

    func testClaudeRegistryIdentityAndExactParent() throws {
        let process = parentRecords.first { $0.pid == 12 }!
        var json: JSONObject = ["pid": 12, "pidDomain": "darwin", "procStart": "Sat Sep 19 07:38:43 2026",
            "kind": "interactive", "parkedJobId": "ca35b27f"]
        func decode() throws -> ClaudeSessionRegistration? {
            ClaudeSessionRegistry.decode(try JSONSerialization.data(withJSONObject: json), process: process,
                processTimeZone: TimeZone(identifier: "Asia/Seoul")!)
        }
        try expectEqual(try decode()?.processID, mainID)
        json["pid"] = 99; try expectNil(try decode())
        json["pid"] = 12; json["procStart"] = "Sat Sep 19 07:38:44 2026"; try expectNil(try decode())
        json["procStart"] = "Sat Sep 19 07:38:43 2026"; json["pidDomain"] = "linux"; try expectNil(try decode())
        let mapped = ClaudeSessionRegistry.parents(sessions: parentSessions, records: parentRecords, registrations: parentRegistrations)
        try expectEqual(mapped, [childID: mainID], "Daemon reparenting must retain the parked main terminal")
        try expect(ClaudeSessionRegistry.parents(sessions: parentSessions, records: parentRecords, registrations: []).isEmpty,
            "Identical projects and one daemon are not parent evidence")
        let ambiguous = parentRegistrations + [.init(processID: fixtureSession(14).id, kind: "interactive", parkedJobID: "ca35b27f")]
        try expect(ClaudeSessionRegistry.parents(sessions: parentSessions, records: parentRecords, registrations: ambiguous).isEmpty)
        var direct = parentRecords
        direct[direct.firstIndex { $0.pid == 20 }!].parent = 12
        let directParents = ClaudeSessionRegistry.parents(sessions: ProcessDiscovery.sessions(direct), records: direct, registrations: [])
        try expectEqual(directParents, [childID: mainID, secondChildID: mainID])
    }

    func testBackgroundHookInheritsMainAndAuditsOrigin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-parent-policy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root), engine = try groupEngine(paths)
        let store = try AuditStore(path: paths.database)
        try store.set("automatic:\(childID)", "true")
        engine.updateDiscovery(parentSessions, records: parentRecords)
        try expect(engine.handleHook(childPayload(id: "off")).isEmpty, "Main OFF overrides a child's previously saved ON")
        try expectEqual(engine.snapshot.sessions.filter { $0.phase != .ended }.count, 3)
        try expect(!engine.snapshot.sessions.contains { $0.id == childID })
        let main = engine.snapshot.sessions.first { $0.id == mainID }!
        try expect(main.canApprove, "A child hook connects the group's approval switch")
        try expectEqual(main.phase, .input)
        try expectEqual(main.backgroundChildren.first?.pendingRequestID, "hook:provider-21:off")
        try expect(main.matchesSearch("ttys037"))
        try engine.setAutomatic(mainID, enabled: true)
        let response = engine.handleHook(childPayload(id: "allowed"))
        let output = response["hookSpecificOutput"] as? JSONObject
        let updated = output?["updatedInput"] as? JSONObject
        try expectEqual(updated?["answers"] as? [String: String], ["이 작업을 허용할까요?": "허용"])
        try expect(engine.handleHook(childPayload(event: "PermissionRequest", id: "allowed")).isEmpty)
        let audit = engine.snapshot.events.first { $0.answer == "허용" }!
        try expectEqual(audit.sessionID, mainID)
        try expectEqual(audit.originSessionID, childID)
        try expectEqual(audit.context?.tty, "/dev/ttys037")
        try expectEqual(audit.context?.pid, 21)
        try expectEqual(store.value("automatic:\(childID)"), "true", "Inheritance does not rewrite independent preferences")
        try engine.setPaused(true)
        try expect(engine.handleHook(childPayload(id: "paused")).isEmpty)
        try engine.setPaused(false)
        var permission = childPayload(event: "PermissionRequest", id: "bash")
        permission["tool_name"] = "Bash"; permission["tool_input"] = ["command": "echo fixture"]
        try expect(!engine.handleHook(permission).isEmpty, "General permissions use the same parent policy")
        try engine.setAutomatic(mainID, enabled: false)
        permission["requestID"] = "off-bash"
        try expect(engine.handleHook(permission).isEmpty)
    }

    func testGroupedQuestionsNoticesAndReadPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-parent-notices-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root)
        var records = parentRecords
        records[records.firstIndex { $0.pid == 20 }!].parent = 12
        let liveRecords = records
        let engine = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { liveRecords })
        engine.updateDiscovery(ProcessDiscovery.sessions(records), records: records)
        for pid: Int32 in [12, 21, 22] { _ = engine.handleHook(childPayload(pid, id: "same", manual: true)) }
        var main = engine.snapshot.sessions.first { $0.id == mainID }!
        try expectEqual(main.backgroundChildren.count, 2)
        try expectEqual(AttentionRequest.candidates(main, paused: false).count, 3, "Concurrent equal text must not overwrite or deduplicate another process")
        var tracker = AttentionTracker()
        let requests = tracker.update(engine.snapshot)
        try expectEqual(requests.count, 3)
        try expect(requests.allSatisfy { $0.sessionID == mainID })
        try expectEqual(Set(requests.compactMap(\.originSessionID)), Set([mainID, childID, secondChildID]))
        try expectEqual(try AttentionRequest.target(sessionID: requests[0].sessionID, sessions: engine.snapshot.sessions).id, mainID)
        try expectEqual(try AttentionRequest.target(sessionID: childID, sessions: engine.snapshot.sessions).id, mainID,
            "An existing child notification opens its verified main after grouping")
        try await Task.sleep(nanoseconds: 900_000_000)
        engine.refreshNotices()
        main = engine.snapshot.sessions.first { $0.id == mainID }!
        try expectEqual(main.unreadNoticeCount, 3)
        try engine.markNotificationsRead(mainID)
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.unreadNoticeCount, 0)
        try expect(requests.allSatisfy { engine.isNotificationRead(sessionID: $0.originSessionID!, sourceKey: $0.notificationKey) })
        _ = engine.handleHook(childPayload(12, event: "UserPromptSubmit", manual: true))
        try expectEqual(AttentionRequest.candidates(engine.snapshot.sessions.first { $0.id == mainID }!, paused: false).count, 2,
            "Main activity cannot erase child questions")
        _ = engine.handleHook(childPayload(21, event: "PostToolUse"))
        var completion = childPayload(21, event: "Stop")
        completion["last_assistant_message"] = "검토 완료"
        _ = engine.handleHook(completion)
        let completed = AttentionRequest.completions(engine.snapshot)
        try expectEqual(completed.first?.sessionID, mainID)
        try expectEqual(completed.first?.originSessionID, childID)
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.phase, .input, "The second child's question still needs review")
        let restarted = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { liveRecords })
        restarted.updateDiscovery(ProcessDiscovery.sessions(records), records: records)
        try expectEqual(restarted.snapshot.sessions.first { $0.id == mainID }?.backgroundChildren.count, 2)
        try expectEqual(restarted.snapshot.sessions.first { $0.id == mainID }?.unreadNoticeCount, 0)
    }

    func testBackgroundFirstHookRestartAndParentExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-parent-lifecycle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root), engine = try groupEngine(paths)
        let store = try AuditStore(path: paths.database)
        try store.set("automatic:\(mainID)", "true")
        try store.set("automatic:\(childID)", "true")
        try expect(!engine.handleHook(childPayload(id: "early")).isEmpty, "First hook discovers the main and restores its policy")
        try expectEqual(engine.snapshot.events.first?.sessionID, mainID)
        let restarted = try groupEngine(paths)
        try expect(!restarted.handleHook(childPayload(id: "restart")).isEmpty)
        let orphanRecords = parentRecords.filter { $0.pid != 12 }
        let orphan = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { orphanRecords })
        try expect(orphan.handleHook(childPayload(id: "orphan")).isEmpty)
        try expectEqual(orphan.snapshot.sessions.first { $0.id == childID }?.automatic, false)
        var reusedRecords = orphanRecords
        var reused = parentRecords.first { $0.pid == 12 }!
        reused.started = "Sat Sep 19 17:38:43 2026"; reusedRecords.append(reused)
        orphan.updateDiscovery(ProcessDiscovery.sessions(reusedRecords), records: reusedRecords)
        try expect(orphan.snapshot.sessions.contains { $0.id == childID }, "A reused main PID and TTY cannot inherit the old relationship")
        try expectEqual(orphan.snapshot.sessions.first { $0.id == childID }?.automatic, false)
        try orphan.setAutomatic(childID, enabled: true)
        try expect(!orphan.handleHook(childPayload(id: "independent")).isEmpty)
    }

    func testParentScreenCannotDuplicateChildHook() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-parent-screen-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try groupEngine(AppPaths(directory: root))
        var found = parentSessions
        found[found.firstIndex { $0.id == mainID }!].channel = .terminalScreen
        engine.updateDiscovery(found, records: parentRecords)
        _ = engine.handleHook(childPayload(manual: true))
        let before = engine.snapshot.sessions.first { $0.id == mainID }!
        let screen = "Do you want to proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel"
        engine.receiveScreen(sessionID: mainID, raw: screen, generation: "mirror", source: .terminalScreen)
        let after = engine.snapshot.sessions.first { $0.id == mainID }!
        try expectEqual(after.backgroundChildren, before.backgroundChildren)
        try expectNil(after.pendingSummary)
        try expectEqual(AttentionRequest.candidates(after, paused: false).count, 1)
    }

    func testParentGroupingAndReadSaveFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-parent-save-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root), engine = try groupEngine(paths)
        _ = engine.handleHook(childPayload(manual: true))
        _ = engine.handleHook(childPayload(12, manual: true))
        try await Task.sleep(nanoseconds: 900_000_000); engine.refreshNotices()
        let before = engine.snapshot.sessions.first { $0.id == mainID }!.unreadNoticeCount
        _ = try CommandRunner.run("/usr/bin/sqlite3", [paths.database,
            "CREATE TRIGGER fail_parent_read BEFORE INSERT ON settings WHEN NEW.key = 'inbox:\(mainID)' BEGIN SELECT RAISE(ABORT, 'fixture'); END;"])
        try expectThrows(try engine.markNotificationsRead(mainID))
        try expectEqual(engine.snapshot.sessions.first { $0.id == mainID }?.unreadNoticeCount, before)
        let restored = try groupEngine(paths)
        restored.updateDiscovery(parentSessions, records: parentRecords)
        try expectEqual(restored.snapshot.sessions.first { $0.id == mainID }?.unreadNoticeCount, before, "Read receipts commit together")
        _ = try CommandRunner.run("/usr/bin/sqlite3", [paths.database, "DROP TABLE settings"])
        let failed = try ApprovalEngine(paths: paths, claudeRegistryReader: { _ in [] }, processReader: { parentRecords })
        var connected = parentSessions
        connected[connected.firstIndex { $0.id == mainID }!].channel = .hook
        failed.updateDiscovery(connected, records: parentRecords, claudeRegistrations: [])
        try failed.setAutomatic(mainID, enabled: true)
        // Break storage after enabling the main, before the first relationship is saved.
        _ = try CommandRunner.run("/usr/bin/sqlite3", [paths.database, "DROP TABLE settings"])
        failed.updateDiscovery(connected, records: parentRecords, claudeRegistrations: parentRegistrations)
        try expect(failed.handleHook(childPayload()).isEmpty)
        try expect(failed.snapshot.sessions.first { $0.id == mainID }?.detail.contains("저장하지 못해") == true)
    }
}
