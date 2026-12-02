import Foundation
import Darwin

struct RemoteFileStamp: Equatable {
    let device: dev_t, inode: ino_t, size: off_t
    let modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int

    init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

actor RemoteWebAssets {
    static let shared = RemoteWebAssets()
    private var cached: [URL: (RemoteFileStamp, RemoteHTTPResponse)] = [:]

    func response(name: String, type: String) throws -> RemoteHTTPResponse {
        let path = "AutoApprove_AutoApproveCore.bundle/RemoteWeb/" + name
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent(path),
            executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/" + path)]
        let file = candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "RemoteWeb")
        guard let file, let stamp = RemoteFileStamp(file.path) else { throw RemoteHTTPError(500, "웹 화면 파일을 찾지 못했습니다.") }
        if let (previous, response) = cached[file], previous == stamp {
            var result = response
            result.contentType = type
            return result
        }
        var result = RemoteHTTPResponse(body: try Data(contentsOf: file), contentType: type)
        // HTML receives a nonce, version or tunnel metadata after loading.
        if !name.hasSuffix(".html") {
            let compressed = result.preparingTransfer(method: "GET", acceptsGzip: true)
            result.cachedGzip = compressed.contentEncoding == "gzip" ? compressed.body : nil
            result.skipCompression = true
        }
        cached[file] = (stamp, result)
        return result
    }
}
