import Foundation
import Darwin

public enum ChromeBridge {
    public static let origin = "chrome-extension://gaolmfegdbebjiiiejliflpjlamipemo/"
    static let name = "com.autoapprove.codex"
    static func socket(_ paths: AppPaths) -> String { paths.directory.appendingPathComponent("chrome.sock").path }

    public static func install(helper: String) throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: helper),
              let source = Bundle.main.resourceURL?.appendingPathComponent("AutoApprove_AutoApproveCore.bundle/ChromeBridge"),
              fm.fileExists(atPath: source.appendingPathComponent("manifest.json").path) else {
            throw AppError.message("패키지에서 Chrome 확장 또는 연결 도구를 찾지 못했습니다.")
        }
        let paths = AppPaths()
        try paths.prepare()
        let folder = paths.directory.appendingPathComponent("ChromeBridge", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in ["worker.js", "tabs.js", "manifest.json"] {
            try Data(contentsOf: source.appendingPathComponent(file)).write(to: folder.appendingPathComponent(file), options: .atomic)
        }
        let hosts = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts")
        try fm.createDirectory(at: hosts, withIntermediateDirectories: true)
        let manifest: JSONObject = ["name": name, "type":"stdio", "description":"AutoApprove Chrome", "path":helper, "allowed_origins":[origin]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: hosts.appendingPathComponent(name + ".json"), options:.atomic)
        return folder
    }

    public static func check() throws {
        let response = try request(paths: AppPaths(), command:["action":"status"], timeout:3)
        guard response["connected"] as? Bool == true else { throw AppError.message("확장 응답을 확인하지 못했습니다.") }
    }

    static func request(paths: AppPaths, command: JSONObject, timeout: Int = 18) throws -> JSONObject {
        do { return try SocketClient.request(path: socket(paths), message: command, timeout: timeout) }
        catch is LocalSocketConnectionFailure { throw AppError.message("Chrome 확장에 연결되지 않았습니다. 연결 설정에서 확장을 설치하고 Chrome에서 활성화하세요.") }
    }

    // Chrome passes the extension origin as argv[1]. Only native messaging frames go to stdout.
    public static func run(paths: AppPaths) throws {
        try paths.prepare()
        let relay = ChromeRelay()
        let server = SocketServer(path: socket(paths), maximumConnections:32, handler:relay.forward, disconnected:relay.remove)
        try server.start()
        defer { server.stop() }
        func read(_ count: Int) throws -> Data? {
            var data = Data()
            while data.count < count {
                guard let bytes = try FileHandle.standardInput.read(upToCount: count - data.count), !bytes.isEmpty else { return nil }
                data.append(bytes)
            }
            return data
        }
        while let header = try read(4) {
            let count = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            guard (1...1_048_576).contains(count), let data = try read(count),
                  let message = try JSONSerialization.jsonObject(with:data) as? JSONObject else { break }
            relay.receive(message)
        }
    }
}

private final class ChromeRelay {
    private let queue = DispatchQueue(label:"autoapprove.chrome.native")
    private var pending: [String: SocketConnection] = [:]

    private func isAllowedPeer(_ peer: URL, _ own: URL, _ command: JSONObject) -> Bool {
        let path = peer.resolvingSymlinksInPath().path
        let host = own.resolvingSymlinksInPath()
        if path == host.path { return true }
        return command["action"] as? String == "status" &&
            path == host.deletingLastPathComponent().appendingPathComponent("AutoApproveApp").path
    }

    func forward(_ command: JSONObject, _ peer: SocketConnection) {
        var buffer = [CChar](repeating:0,count:4096)
        guard let pid = peer.processID, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              let own = Bundle.main.executableURL,
              isAllowedPeer(URL(fileURLWithPath:String(cString:buffer)), own, command) else {
            peer.send(["error":"AutoApprove 전용 연결입니다."]); return
        }
        queue.async {
            do {
                let id = UUID().uuidString
                let data = try JSONSerialization.data(withJSONObject:["id":id,"command":command])
                guard data.count < 1_048_576 else { throw AppError.message("요청이 너무 큽니다.") }
                var length = UInt32(data.count).littleEndian
                let frame = withUnsafeBytes(of:&length) { Data($0) } + data
                self.pending[id] = peer
                try FileHandle.standardOutput.write(contentsOf:frame)
            } catch {
                self.remove(peer.id)
                peer.send(["error":error.localizedDescription])
            }
        }
    }

    func receive(_ message: JSONObject) {
        guard let id = message["id"] as? String else { return }
        let peer = queue.sync { pending.removeValue(forKey:id) }
        peer?.send(message)
    }

    func remove(_ id: String) {
        queue.async { self.pending = self.pending.filter { $0.value.id != id } }
    }
}
