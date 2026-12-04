import AutoApproveCore
import CryptoKit
import Foundation

func waitForFixtureSignal(_ signal: DispatchSemaphore, timeout: DispatchTimeInterval) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: signal.wait(timeout: .now() + timeout) == .success) }
    }
}

extension ApprovalTests {
    @MainActor func testAccountLoginIsolationAndCancellationDuringPreparation() async throws {
        let launch: AgentAccountServices.PreparedLaunch = {
            try ManagedPTY(cwd: "/private/tmp", command: ["/bin/sleep", "30"])
        }
        let services = AgentAccountServices(home: "/private/tmp", check: { .init(agent: $0, phase: "signedOut") }, launch: { _ in try launch() })
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), spawned = DispatchSemaphore(value: 0)
        var slow = services
        slow.prepareLaunch = { _ in
            entered.signal()
            guard release.wait(timeout: .now() + 5) == .success else { throw AppError.message("Fixture preparation timed out") }
            return { spawned.signal(); return try launch() }
        }
        let native = slow
        let accounts = AgentAccounts(services: services, codexServices: { _ in native })
        defer { release.signal(); accounts.stop() }
        let pin = try RemoteTunnelPIN.create("123456")
        let node = UUID().uuidString
        let hello = accounts.hello(node: node, pin: pin)
        let client = Curve25519.KeyAgreement.PrivateKey()
        let server = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(base64Encoded: hello["publicKey"] as! String)!)
        let secret = try client.sharedSecretFromKeyAgreement(with: server)
        let keyID = hello["keyID"] as! String
        func request(_ object: JSONObject) async throws -> JSONObject {
            let id = UUID().uuidString
            let aad = Data("AutoApprove accounts v1:\(node):\(keyID):\(id)".utf8)
            let key = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: aad, outputByteCount: 32)
            var body = object
            body["time"] = Date().timeIntervalSince1970 * 1000
            let data = try ChaChaPoly.seal(JSONSerialization.data(withJSONObject: body), using: key, authenticating: aad)
            let response = try await accounts.encrypted(["version": 1, "keyID": keyID, "request": id,
                "publicKey": client.publicKey.rawRepresentation.base64EncodedString(), "payload": data.combined.base64EncodedString()], node: node, pin: pin)
            let box = try ChaChaPoly.SealedBox(combined: Data(base64Encoded: response["payload"] as! String)!)
            return try JSONSerialization.jsonObject(with: ChaChaPoly.open(box, using: key, authenticating: aad + Data(".reply".utf8))) as! JSONObject
        }
        let unlock = try await request(["action": "unlock", "pin": "123456"])
        guard let token = unlock["token"] as? String else { throw AppError.message("Fixture login grant failed") }
        let started = try await request(["action": "begin", "agent": "claude", "id": UUID().uuidString, "token": token])
        try expectEqual(started["phase"] as? String, "starting")
        try expect(accounts.busy && !accounts.codexLoginActive)
        let original = accounts.privateTTYs
        try expectEqual(original.count, 1)
        try accounts.beginNativeCodexLogin(.init(home: "/private/tmp", executable: "codex"))
        try expect(await waitForFixtureSignal(entered, timeout: .seconds(2)))
        try expect(accounts.codexLoginActive)
        let duplicate = try await request(["action": "begin", "agent": "codex", "id": UUID().uuidString, "token": token])
        try expectEqual(duplicate["status"] as? Int, 409)
        accounts.cancelNativeCodexLogin()
        release.signal()
        try expectEqual(accounts.nativeCodexLogin?.phase, "cancelled")
        try expect(accounts.busy && !accounts.codexLoginActive)
        try expectEqual(accounts.privateTTYs, original)
        try expect(await !waitForFixtureSignal(spawned, timeout: .milliseconds(150)))
    }
}

extension ApprovalTests {
    @MainActor func testDiagnosticHomesKeepLiveProcessesAndRecoveryShells() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(directory: root)
        try paths.prepare()
        let missing = root.appendingPathComponent("retired").path
        let liveHome = try CodexAccountTransitionTarget.canonicalHome(root.appendingPathComponent("active").path)
        let recoveringHome = root.appendingPathComponent("recovering").path
        let helperHome = root.appendingPathComponent("helper-only").path
        try FileManager.default.createDirectory(atPath: helperHome, withIntermediateDirectories: true)
        let standaloneHome = try CodexAccountTransitionTarget.canonicalHome(root.appendingPathComponent("standalone").path)
        let externalHome = "/Volumes/AutoApprove-fixture-" + UUID().uuidString + "/unmounted-home"
        let rows = ProcessDiscovery.parse("""
        60050 1 ttys050 60050 60051 Tue Dec 1 11:10:00 2026 /bin/zsh
        60051 60050 ttys050 60051 60051 Tue Dec 1 11:11:00 2026 /fixture/codex
        60052 1 ?? 60052 0 Tue Dec 1 11:12:00 2026 /fixture/codex
        60053 1 ?? 60053 0 Tue Dec 1 11:13:00 2026 /fixture/codex
        60054 1 ttys054 60054 60054 Tue Dec 1 11:14:00 2026 /fixture/codex
        """)
        let original = AgentSession(id: rows[1].key, agent: .codex, pid: rows[1].pid, started: rows[1].started,
                                   tty: "/dev/ttys050", cwd: root.path, terminal: .terminal)
        let last = rows[4]
        let standalone = AgentSession(id: last.key, agent: .codex, pid: last.pid, started: last.started,
                                      tty: "/dev/" + last.tty, cwd: root.path, terminal: .terminal)
        var expired = original
        expired.id = "expired"; expired.pid += 90
        var goneShell = rows[0]; goneShell.pid += 90
        var gone = CodexSessionAttachment(context: .init(session: expired, process: rows[1], shell: goneShell, conversationID: nil), home: missing)
        gone.phase = .review
        var recovering = CodexSessionAttachment(context: .init(session: expired, process: rows[1], shell: rows[0], conversationID: nil), home: recoveringHome)
        recovering.phase = .waitingShell
        var external = gone
        external.home = externalHome
        let store = try AuditStore(path: paths.database)
        try store.set("codexSessionAttachments", String(decoding: JSONEncoder().encode(["expired":gone, "recoverable":recovering, "external":external]), as: UTF8.self))
        let target = CodexAccountTransitionTarget(home: liveHome, executable: "/fixture/codex", witnesses: [
            .init(pid: original.pid, started: original.started, tty: original.tty, threadID: nil)])
        let services = CodexManagedServerServices(inspect: { _,_ in .init(phase: .running, version: "0.166.0", detail: "fixture") },
                                                 prepare: { _,_ in throw AppError.message("Unexpected server mutation") })
        let engine = try ApprovalEngine(paths: paths, processReader: { rows }, codexGroupReader: { _ in nil },
            codexGroupEnvironment: { process in
                let homes: [Int32: String] = [60051:liveHome, 60052:missing, 60053:helperHome, 60054:standaloneHome]
                return homes[process.pid].map { ["CODEX_HOME":$0] }
            }, isolateByDefault: true,
            codexAccountTargets: { _ in [target] }, codexManagedServers: services)
        defer { engine.stop() }
        engine.updateDiscovery([original, standalone], records: rows)
        let start = ContinuousClock.now
        let report = await engine.diagnostics(nodeID: "fixture", name: "fixture")
        try expect(start.duration(to: .now) < .seconds(2))
        let servers = report["servers"] as? [JSONObject] ?? []
        try expect(servers.contains { $0["id"] as? String == RemoteDiagnostics.homeID(liveHome) && $0["phase"] as? String == "running" })
        try expect(servers.contains { $0["id"] as? String == RemoteDiagnostics.homeID(standaloneHome) })
        try expect(!servers.contains { $0["id"] as? String == RemoteDiagnostics.homeID(helperHome) })
        try expect(!servers.contains { $0["id"] as? String == RemoteDiagnostics.homeID(missing) })
        let attachments = report["attachments"] as? [JSONObject] ?? []
        try expect(attachments.contains { $0["serverID"] as? String == RemoteDiagnostics.homeID(recoveringHome) && $0["current"] as? Bool == true })
        try expect(!attachments.contains { $0["serverID"] as? String == RemoteDiagnostics.homeID(missing) })
        try expect(!servers.contains { $0["id"] as? String == RemoteDiagnostics.homeID(externalHome) })
        try expect(attachments.contains { $0["serverID"] as? String == RemoteDiagnostics.homeID(externalHome) })
    }
}
