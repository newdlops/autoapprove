import Foundation
import Darwin

/// Observe the daemon that actually answers this home. Diagnostic results are
/// never consumed by prepare, login switching or session launch authorization.
enum CodexRunningServerDiagnostic {
    static func read(home: String) throws -> CodexManagedServerStatus? {
        let home = try CodexAccountTransitionTarget.canonicalHome(home)
        guard let socket = CodexQueueConnection.socketPath(home: home) else { return nil }
        var before = stat(), after = stat()
        guard lstat(socket, &before) == 0, before.st_uid == getuid(), before.st_mode & S_IFMT == S_IFSOCK else { return nil }
        let connection = try CodexQueueConnection(home: home, timeout: 1.6)
        let peer = try CodexOfficialExecutable.verifyServer(connection)
        guard let reportedHome = connection.initializedHome,
              try CodexAccountTransitionTarget.canonicalHome(reportedHome) == home,
              let version = version(from: connection.initializedAgent) else { return nil }
        guard try isManagedDaemon(home: home, pid: pid_t(peer.pid)) else { return nil }
        let autoStart: Bool?
        do { autoStart = try autoStartEnabled { try connection.request("experimentalFeature/list", $0) } }
        catch let error as RemoteHTTPError where error.diagnostics?["rpcCode"] == "-32601" { autoStart = nil }
        guard try connection.nativePeerIdentity().identity == peer,
              CodexQueueConnection.socketPath(home: home) == socket, lstat(socket, &after) == 0,
              after.st_uid == before.st_uid, after.st_dev == before.st_dev, after.st_ino == before.st_ino else {
            throw AppError.message("조회 중 관리형 서버 연결이 바뀌었습니다.")
        }
        return .init(phase: .running, version: version, detail: "이 홈의 관리형 Codex 서버가 실행 중입니다.", autoStartEnabled: autoStart)
    }

    static func version(from agent: String?) -> String? {
        guard let agent, let product = agent.split(separator: " ").first,
              let delimiter = product.lastIndex(of: "/") else { return nil }
        let value = String(product[product.index(after: delimiter)...])
        guard value.utf8.count <= 32, value.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              CodexAccountTransitionLocal.supported(value) else { return nil }
        return value
    }

    private static func isManagedDaemon(home: String, pid: pid_t) throws -> Bool {
        struct Record: Decodable {
            struct Identity: Decodable { let startSeconds: UInt64, startMicroseconds: UInt64 }
            let pid: Int32, processIdentity: Identity
        }
        var kernel = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: kernel))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &kernel, size) == size,
              kernel.pbi_uid == getuid() else { return false }
        for file in ["daemon.pid", "app-server.pid"] {
            let fd = open(home + "/app-server-daemon/" + file, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_mode & 0o022 == 0, (1...8192).contains(info.st_size),
                  let data = try handle.read(upToCount: 8193), data.count == info.st_size,
                  let record = try? JSONDecoder().decode(Record.self, from: data) else { continue }
            if record.pid == pid, record.processIdentity.startSeconds == kernel.pbi_start_tvsec,
               record.processIdentity.startMicroseconds == kernel.pbi_start_tvusec { return true }
        }
        // A version or backend without a matching PID record uses full CLI inspection.
        return false
    }

    static func autoStartEnabled(request: (JSONObject) throws -> JSONObject) throws -> Bool? {
        var cursor: String?, seen: Set<String> = []
        for _ in 0..<8 {
            var parameters: JSONObject = ["limit": 100]
            if let cursor { parameters["cursor"] = cursor }
            let page = try request(parameters)
            guard let features = page["data"] as? [JSONObject] else { return nil }
            if let flag = features.first(where: { $0["name"] as? String == "daemon_auto_start" }) { return flag["enabled"] as? Bool }
            guard let next = page["nextCursor"] as? String, !next.isEmpty, seen.insert(next).inserted else { return nil }
            cursor = next
        }
        return nil
    }
}
