import Foundation
import JavaScriptCore
import AutoApproveCore

private actor BoundLocationProbe {
    private(set) var active = 0
    private(set) var peak = 0
    private(set) var calls: [String: Int] = [:]
    let slow: Set<String>
    init(slow: Set<String>) { self.slow = slow }
    func read(_ session: AgentSession, location: CodexThreadLocation) async -> CodexThreadLocation {
        active += 1
        peak = max(peak, active)
        calls[session.id, default: 0] += 1
        defer { active -= 1 }
        if slow.contains(session.id) {
            // A transport which acknowledges cancellation only when its socket returns.
            await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
        }
        return location
    }
}

extension ApprovalTests {
    private func boundQuestionSessions(_ count: Int) -> [AgentSession] {
        (0..<count).map { index in
            var session = AgentSession(id: "bound-\(index)", agent: .codex, pid: Int32(42100 + index), started: "start-\(index)",
                                       tty: "/dev/fixture-\(index)", cwd: "/fixture", terminal: .terminal)
            session.codexApprovalBinding = .init(threadID: "root", title: "fixture")
            return session
        }
    }

    func testBoundCodexQuestionCollectionIsolatesSlowSessions() async throws {
        let db = try HistoryFixture()
        let location = db.location, sessions = boundQuestionSessions(7)
        let slow = sessions[0], probe = BoundLocationProbe(slow: [slow.id])
        let collector = CodexQuestionCollector(fileReader: { _,_ in [] },
            boundLocation: { await probe.read($0, location: location) })
        let start = ContinuousClock.now
        let results = await collector.collect(sessions)
        try expect(start.duration(to: .now) < .seconds(1), "A slow server must not hold healthy questions")
        try expectEqual(results.map(\.sessionID), sessions.map(\.id))
        for update in results.dropFirst() { try expectEqual(update.questions?.map(\.title), ["첫 질문"]) }
        try expectNil(results.first?.questions, "A pending connection cannot report an empty queue")
        try expect(await probe.peak <= 4)
        try await Task.sleep(until: start + .seconds(2), clock: .continuous)
        let timedOut = await collector.collect([slow], partial: true)
        try expect(timedOut.first?.error?.contains("시간") == true, "The session deadline must outlive the fast publication window")
        try expectNil(timedOut.first?.questions)
        try expectEqual(await probe.calls[slow.id], 1, "An uncooperative socket retains its physical slot after timeout")
    }

    func testBoundCodexQuestionCollectionBoundsCancelledWork() async throws {
        let db = try HistoryFixture(), sessions = boundQuestionSessions(9)
        let location = db.location, probe = BoundLocationProbe(slow: Set(sessions.prefix(4).map(\.id)))
        let collector = CodexQuestionCollector(fileReader: { _,_ in [] },
            boundLocation: { await probe.read($0, location: location) })
        let first = Task { await collector.collect(Array(sessions.prefix(4))) }
        let deadline = ContinuousClock.now + .seconds(1)
        while await probe.active < 4, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try expectEqual(await probe.active, 4)
        first.cancel()
        try expect(await first.value.isEmpty)
        for _ in 0..<3 {
            let interrupted = Task { await collector.collect(Array(sessions.suffix(5))) }
            try await Task.sleep(for: .milliseconds(25))
            interrupted.cancel()
            _ = await interrupted.value
        }
        try expectEqual(await probe.calls.values.reduce(0, +), 4, "Cancelled calls cannot create extra physical sockets")
        let recoveryDeadline = ContinuousClock.now + .seconds(4)
        while await probe.active > 0, ContinuousClock.now < recoveryDeadline { try await Task.sleep(for: .milliseconds(20)) }
        let recovered = await collector.collect(Array(sessions.suffix(5)))
        try expect(recovered.allSatisfy { $0.questions?.first?.title == "첫 질문" })
        try expect(await probe.peak <= 4)
    }

    func testCodexQuestionWriterWaitExpiresWithoutStealingOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try ApprovalEngine(paths: .init(directory: root), processReader: { [] })
        defer { engine.stop() }
        let release = try await engine.reserveQuestionWriter("one")
        let other = try await engine.reserveQuestionWriter("two", timeout: 0.05)
        other()
        func expectTimeout() async throws {
            let start = ContinuousClock.now
            do { _ = try await engine.reserveQuestionWriter("one", timeout: 0.08) }
            catch {
                try expect(error.localizedDescription.contains("대기 시간"))
                try expect(start.duration(to: .now) < .seconds(1))
                return
            }
            throw AppError.message("A waiter stole an active question writer")
        }
        try await expectTimeout()
        let cancelled = Task { try await engine.reserveQuestionWriter("one") }
        await Task.yield()
        cancelled.cancel()
        do { _ = try await cancelled.value; throw AppError.message("A cancelled waiter became the writer") }
        catch is CancellationError {}
        release()
        let successor = try await engine.reserveQuestionWriter("one")
        release()
        try await expectTimeout()
        successor()
        let last = try await engine.reserveQuestionWriter("one")
        last()
    }

    func testCodexStructuredQuestionRepliesMatchExactItemAndIndex() throws {
        let request=CodexQuestionHistory.Item(ordinal:1,json:["type":"agentMessage","id":"call_one","delivery":"async",
            "questions":[["title":"같은 질문"],["title":"같은 질문"]]])
        func reply(_ call:String="call_one",index:Any=1,title:String="같은 질문",value:String="답변") throws -> CodexQuestionHistory.Item {
            let key=String(decoding:try JSONSerialization.data(withJSONObject:["request_user_input_async",call,index]),as:UTF8.self)
            let payload=String(decoding:try JSONSerialization.data(withJSONObject:[["answer":value,"question":title,"questionItemId":key]]),as:UTF8.self)
            return answer("<send_user_message_question_reply>\n"+payload+"\n</send_user_message_question_reply>",ordinal:2)
        }
        let pending=CodexQuestionHistory.pending(threadID:"root",items:[request,try reply()])
        try expectEqual(pending.map(\.id),["codex:root:call_one:0"],"Same-title siblings require the exact index")
        for invalid in [try reply("other"),try reply(index:-1),try reply(index:true),try reply(title:"다른 질문"),try reply(value:" ")] {
            try expectEqual(CodexQuestionHistory.pending(threadID:"root",items:[request,invalid]).count,2)
        }
        let ordinary=answer("다음 작업도 계속해주세요.",ordinal:3)
        try expectEqual(CodexQuestionHistory.pending(threadID:"root",items:[request,try reply(),ordinary]).count,1)
        try expectEqual(CodexQuestionHistory.pending(threadID:"root",items:[try reply(),request]).count,1,"Order follows recorded ordinals")
    }
    func testCodexHistoryCompactCacheMatchesRawDecisionsAndOldEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-history-projection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("history.sqlite").path
        func sql(_ text: String) throws {
            let result = try CommandRunner.run("/usr/bin/sqlite3", [database], input: Data(text.utf8))
            try expectEqual(result.status, 0, result.error)
        }
        try sql("CREATE TABLE thread_history_projection_state(thread_id TEXT PRIMARY KEY,next_rollout_ordinal INTEGER); INSERT INTO thread_history_projection_state VALUES('root',1); CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,rollout_ordinal INTEGER,item_type TEXT,updated_at_ordinal INTEGER,item_json TEXT); CREATE INDEX idx_thread_items_page ON thread_items(thread_id,rollout_ordinal); CREATE INDEX idx_thread_items_updated_page ON thread_items(thread_id,updated_at_ordinal);")
        let location = CodexThreadLocation(threadID: "root", database: database), reader = CodexHistoryReader()
        var rows: [(String, CodexQuestionHistory.Item)] = [], revision: Int64 = 100
        func check() throws {
            try expectEqual(try reader.read(location), CodexQuestionHistory.pending(threadID: "root", items: rows.map(\.1)),
                "Cached decisions must equal the raw transcript, including old-row edits")
        }
        func apply(_ key: String, _ item: CodexQuestionHistory.Item) throws {
            revision += 10
            let json = String(decoding: try JSONSerialization.data(withJSONObject: item.json), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
            let type = item.json["type"] as! String
            try sql("DELETE FROM thread_items WHERE item_id='\(key)'; INSERT INTO thread_items VALUES('root','\(key)',\(item.ordinal),'\(type)',\(revision),'\(json)'); UPDATE thread_history_projection_state SET next_rollout_ordinal=\(revision + 1) WHERE thread_id='root';")
            if let index = rows.firstIndex(where: { $0.0 == key }) { rows[index] = (key, item) }
            else { rows.append((key, item)) }
            try check()
        }
        let title = "예시  질문"
        var first = asyncQuestion("main", title, ordinal: 1)
        first.json["unused"] = String(repeating: "unused agent metadata ", count: 10_000)
        try apply("main", first)
        try apply("user", answer(String(repeating: "ordinary content ", count: 4_096), ordinal: 2))
        try expectEqual(try reader.read(location)[0].hasLaterUserMessage, true)
        try apply("user", answer(" \r\n\t", ordinal: 2))
        try expectNil(try reader.read(location)[0].hasLaterUserMessage)
        let bundle = CodexQuestionHistory.Item(ordinal: 3, json: ["type":"agentMessage","id":"bundle","delivery":"async",
            "questions":[[:],["title":"둘째 질문","options":["하나","둘"],"multiSelect":true],["title":" \n","unused":"ignored"]]])
        try apply("bundle", bundle)
        try expectEqual(try reader.read(location).last?.id, "codex:root:bundle:1", "Invalid positions must not renumber valid requests")
        let consumesID = CodexQuestionHistory.Item(ordinal: 4, json: ["type":"agentMessage","id":"consumed","delivery":"async"])
        try apply("consumes", consumesID)
        try apply("duplicate", asyncQuestion("consumed", "다시 보이는 질문", ordinal: 5))
        try expectEqual(try reader.read(location).count, 2, "Missing question arrays must still preserve duplicate-ID handling")
        try apply("reply", answer("> 예시 질문\n답변\n> 둘째 질문\n둘", ordinal: 6))
        try expect(try reader.read(location).isEmpty)
        try apply("reply", answer("> 예시 질문", ordinal: 6))
        try expectEqual(try reader.read(location).count, 2, "Editing an old answer back to a quote must restore the unanswered requests")
        try apply("consumes", answer("", ordinal: 4))
        try expectEqual(try reader.read(location).count, 3, "An old ID-suppression row may change into an ineffective user row")
        try apply("late", asyncQuestion("late", "나중 질문", ordinal: 7))
        try apply("empty-quote", answer(">\nanswer", ordinal: 8))
        try expect(try reader.read(location).last?.hasLaterUserMessage == nil, "An answered empty quote is not ordinary unquoted input")
        try sql("UPDATE thread_history_projection_state SET next_rollout_ordinal=0 WHERE thread_id='root';")
        try check()
    }
    private func asyncQuestion(_ id: String, _ title: String, ordinal: Int64, options: [String] = ["하나", "둘", "셋"]) -> CodexQuestionHistory.Item {
        .init(ordinal: ordinal, json: ["type": "agentMessage", "id": id, "delivery": "async", "questions": [["title": title, "options": options]]])
    }
    private func answer(_ text: String, ordinal: Int64) -> CodexQuestionHistory.Item {
        .init(ordinal: ordinal, json: ["type": "userMessage", "id": "user-\(ordinal)", "content": [["type": "text", "text": text]]])
    }
    func testCodexQuestionResolution() throws {
        let a = asyncQuestion("a", "어느 작업부터 할까요?", ordinal: 1)
        let b = asyncQuestion("b", "검증 범위를 정해주세요.", ordinal: 3)
        var rows = [a, answer("작업을 계속해줘", ordinal: 2), b]
        try expectEqual(CodexQuestionHistory.pending(threadID: "root", items: rows).count, 2)
        rows.append(answer("> 어느 작업부터 할까요?", ordinal: 4))
        rows.append(answer("예시: > 검증 범위를 정해주세요.\n전체", ordinal: 5))
        try expectEqual(CodexQuestionHistory.pending(threadID: "root", items: rows).count, 2, "A quote alone or embedded example cannot resolve a question")
        rows.append(answer("> 검증 범위를 정해주세요.\n\n전체", ordinal: 6))
        try expectEqual(CodexQuestionHistory.pending(threadID: "root", items: rows).map(\.title), ["어느 작업부터 할까요?"])
        rows.append(answer("> 어느 작업부터 할까요?\n\n첫 번째", ordinal: 7))
        try expect(CodexQuestionHistory.pending(threadID: "root", items: rows).isEmpty)
        rows.append(asyncQuestion("new", a.json["questions"].flatMap { ($0 as? [JSONObject])?.first?["title"] as? String }!, ordinal: 8))
        try expectEqual(CodexQuestionHistory.pending(threadID: "root", items: rows).count, 1)
        rows.append(asyncQuestion("duplicate-title", "어느 작업부터 할까요?", ordinal: 9))
        rows.append(answer("> 어느 작업부터 할까요?\n첫 번째", ordinal: 10))
        try expectEqual(CodexQuestionHistory.pending(threadID: "root", items: rows).count, 2, "Ambiguous identical titles must not erase either request")
        let bundle = CodexQuestionHistory.Item(ordinal: 1, json: ["type": "agentMessage", "id": "bundle", "delivery": "async", "questions": [["title": "첫 질문", "options": []], ["title": "둘째 질문", "options": ["예", "아니오"]]]])
        let partial = CodexQuestionHistory.pending(threadID: "root", items: [bundle, answer("> 첫 질문\n자유 입력", ordinal: 2)])
        try expectEqual(partial.count, 1); try expectEqual(partial[0].title, "둘째 질문")
    }

    func testCodexHistoryReadOnlyAndIncremental() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aa-codex-history-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("history.sqlite").path
        func sql(_ text: String) throws {
            let result = try CommandRunner.run("/usr/bin/sqlite3", [db, text])
            try expectEqual(result.status, 0, result.error)
        }
        func insert(_ item: CodexQuestionHistory.Item, thread: String = "root") throws {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: item.json), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
            let id = item.json["id"] as! String, type = item.json["type"] as! String
            try sql("INSERT INTO thread_items VALUES ('\(thread)','\(id)',\(item.ordinal),'\(type)',\(item.ordinal),'\(json)');")
        }
        try sql("CREATE TABLE thread_history_projection_state (thread_id TEXT PRIMARY KEY, next_rollout_ordinal INTEGER); CREATE TABLE thread_items (thread_id TEXT, item_id TEXT, rollout_ordinal INTEGER, item_type TEXT, updated_at_ordinal INTEGER, item_json TEXT); CREATE INDEX idx_thread_items_page ON thread_items(thread_id,rollout_ordinal); CREATE INDEX idx_thread_items_updated_page ON thread_items(thread_id,updated_at_ordinal); INSERT INTO thread_history_projection_state VALUES ('root',4);")
        try insert(asyncQuestion("a", "첫 질문", ordinal: 1))
        try insert(asyncQuestion("b", "둘째 질문", ordinal: 2))
        try insert(asyncQuestion("unrelated", "다른 터미널", ordinal: 3), thread: "other")
        let location = CodexThreadLocation(threadID: "root", database: db), reader = CodexHistoryReader()
        let first = try reader.read(location)
        try expectEqual(first.count, 2); try expectEqual(try reader.read(location), first)
        try insert(answer("> 첫 질문\n답변", ordinal: 4))
        try sql("UPDATE thread_history_projection_state SET next_rollout_ordinal=5;")
        let remaining = try reader.read(location)
        try expectEqual(remaining.map(\.title), ["둘째 질문"])
        try expectEqual(try CodexHistoryReader().read(location), remaining, "Restart reconstructs unanswered questions")
        try sql("UPDATE thread_items SET updated_at_ordinal=5 WHERE item_id='a'; UPDATE thread_history_projection_state SET next_rollout_ordinal=6;")
        try expectEqual(try reader.read(location), remaining, "An older projection update cannot resurrect an answered question")
        let missing = root.appendingPathComponent("missing.sqlite").path
        try expectThrows(try reader.read(CodexThreadLocation(threadID: "root", database: missing)))
        try expectFalse(FileManager.default.fileExists(atPath: missing), "Read-only access must never create a Codex database")
        try sql("DROP TABLE thread_items;")
        try expectThrows(try reader.read(location))
    }

    func testCodexThreadBinding() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("aa-codex-binding-" + UUID().uuidString)
        let day = home.appendingPathComponent("sessions/2026/09/21")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func rollout(_ id: String, source: Any) throws -> String {
            let url = day.appendingPathComponent("rollout-\(id).jsonl")
            var data = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": id, "source": source]])
            data.append(10); try data.write(to: url); return url.path
        }
        let root = try rollout("root", source: "cli"), child = try rollout("child", source: ["subagent": ["parent_thread_id": "root"]])
        let files = CodexThreadLocation.openFiles("p42\nn\(root)\nn\(child)\np99\nn/unrelated/path\n")
        let location = try CodexThreadLocation.locate(paths: files[42]!)
        try expectEqual(location.threadID, "root")
        try expectEqual(location.database, home.appendingPathComponent("thread_history_1.sqlite").path)
        try expectEqual(try CodexThreadLocation.locate(paths: [root, root]), location,
            "Duplicate descriptor paths should parse the rollout header once and preserve binding")
        try expectThrows(try CodexThreadLocation.locate(paths: [child]))
        let other = try rollout("other", source: "cli")
        try expectThrows(try CodexThreadLocation.locate(paths: [root, other]))
    }

    func testConcurrentCodexAttentionAndDismissal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-codex-engine-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(directory: directory), engine = try ApprovalEngine(paths: paths)
        var session = AgentSession(id: "process:42:first", agent: .codex, pid: 42, started: "first", tty: "/dev/fixture", cwd: "/tmp/project", terminal: .terminal)
        session.phase = .working; session.channel = .terminalScreen
        engine.updateDiscovery([session], records: [])
        let questions = CodexQuestionHistory.pending(threadID: "root", items: [asyncQuestion("a", "첫 질문", ordinal: 1), asyncQuestion("b", "둘째 질문", ordinal: 2)])
        let update = CodexQuestionUpdate(sessionID: session.id, questions: questions)
        engine.updateCodexQuestions([update])
        try expectEqual(engine.snapshot.sessions[0].phase, .working)
        try expect(engine.snapshot.sessions[0].needsReview)
        var tracker = AttentionTracker()
        let first = tracker.update(engine.snapshot)
        try expectEqual(first.count, 2); try expectEqual(engine.snapshot.attentionCount, 2)
        engine.updateCodexQuestions([update]); try expectEqual(tracker.update(engine.snapshot), first)
        engine.receiveScreen(sessionID: session.id, raw: "• Working (esc to interrupt)\n›\n? for shortcuts", generation: "fixture")
        try expectEqual(tracker.update(engine.snapshot), first, "A screen without a question cannot clear the queue")
        engine.updateCodexQuestions([CodexQuestionUpdate(sessionID: session.id, error: "一時的な読み込み失敗")])
        try expectEqual(tracker.update(engine.snapshot), first, "Keep the last known queue during transient errors")
        try engine.dismissQuestion(sessionID: session.id, questionID: questions[0].id)
        let remaining = tracker.update(engine.snapshot)
        try expectEqual(remaining.map(\.id), [first[1].id], "Dismissing one question preserves the other's notification")
        engine.updateCodexQuestions([update]); try expectEqual(tracker.update(engine.snapshot), remaining)
        let reopened = try ApprovalEngine(paths: paths)
        reopened.updateDiscovery([session], records: []); reopened.updateCodexQuestions([update])
        try expectEqual(reopened.snapshot.sessions[0].questions.map(\.summary), [questions[1].summary])
        engine.updateDiscovery([], records: []); engine.updateCodexQuestions([update])
        try expect(tracker.update(engine.snapshot).isEmpty, "A late collector result cannot resurrect an ended session")
        session.queuedQuestions = questions; session.phase = .input; session.pendingSummary = questions[0].summary
        try expectEqual(AttentionRequest.candidates(session, paused: false).count, 2, "Visible copy of queued question is not a third notification")
    }

    func testTerminalTitleContract() throws {
        let context = JSContext()!
        context.evaluateScript("""
        function Application() { return { running:()=>true, windows:()=>[
          {name:()=> '선택한 창 제목', tabs:()=>[
            {tty:()=>'/dev/1',contents:()=>'',customTitle:()=> '내 탭 제목', selected:()=>false},
            {tty:()=>'/dev/2',contents:()=>'',customTitle:()=>'',selected:()=>true},
            {tty:()=>'/dev/3',contents:()=>'',customTitle:()=>'',selected:()=>false}]},
          {name:()=>{throw Error('title unavailable')},tabs:()=>[
            {tty:()=>'/dev/4',contents:()=> 'still readable',customTitle:()=>{throw Error('closed title')}}]}
        ]}; }
        """)
        let value = context.evaluateScript(try TerminalAdapter.screenScript(ttys: ["/dev/1", "/dev/2", "/dev/3", "/dev/4"]))!
        try expectNil(context.exception)
        let snapshot = try JSONDecoder().decode(TerminalSnapshot.self, from: Data(value.toString().utf8))
        try expectEqual(snapshot.screens.map(\.title), ["내 탭 제목", "선택한 창 제목", nil, nil])
        try expectEqual(snapshot.screens.last?.contents, "still readable")
        try expect(snapshot.failures.isEmpty, "An unavailable optional title must not break approval collection")
    }
}
