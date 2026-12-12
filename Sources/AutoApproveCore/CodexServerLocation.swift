import Foundation
import Darwin
import TerminalInputSupport

/// Accept a launch home only when the original process is connected to its
/// exact user-owned control socket. Never guess by project or recent history.
public enum CodexServerLocation {
    /// argv[0] may be just "codex" for a normal PATH launch. Resolve the
    /// executable from the kernel, never from cwd or an unrelated PATH entry.
    static func executable(_ record:ProcessRecord) -> String? {
        resolveExecutable(record, snapshotOnly: false)
    }

    /// Read-only diagnostics already have a process snapshot. Recheck its binding
    /// against the kernel without rereading argv or discovering its parent chain.
    package static func observedExecutable(_ record: ProcessRecord) -> String? {
        resolveExecutable(record, snapshotOnly: true)
    }

    /// An updater can unlink a running TUI's binary. Only connected account
    /// discovery supplies a replacement command. Never reuse it for a relaunch.
    static func resolveExecutable(_ record: ProcessRecord, snapshotOnly: Bool,
                                  whenUnlinked: () -> String? = { nil }) -> String? {
        guard record.pid > 0, record.agent == .codex else { return nil }
        func sameOriginal() -> Bool {
            snapshotOnly || (try? ProcessDiscovery.read(pid:record.pid))?.contains {
                $0.key==record.key && $0.tty==record.tty && $0.executable==record.executable && $0.agent == .codex
            } == true
        }
        func info() -> proc_bsdinfo? {
            var value = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(record.pid, PROC_PIDTBSDINFO, 0, &value, size) == size,
                  value.pbi_uid == getuid(), value.pbi_pid == UInt32(record.pid),
                  value.pbi_status != UInt32(SZOMB),
                  ProcessStartTime.string(seconds: Int64(clamping: value.pbi_start_tvsec)) == record.started,
                  NativeTerminalDevice.name(Int32(bitPattern: value.e_tdev)) == record.tty else { return nil }
            return value
        }
        func isCodex(_ info: proc_bsdinfo) -> Bool {
            withUnsafeBytes(of: info.pbi_comm) { $0.prefix(while: { $0 != 0 }).elementsEqual("codex".utf8) }
        }
        guard sameOriginal(), let before = info() else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var path: String?
        errno = 0
        if proc_pidpath(record.pid, &buffer, UInt32(buffer.count)) > 0 {
            guard let end = buffer.firstIndex(of: 0), end > 0 else { return nil }
            var identity = record
            identity.executable = String(decoding: buffer[..<end], as: UTF8.self)
            guard identity.executable.hasPrefix("/"), identity.agent == .codex else { return nil }
            var binary = stat()
            if stat(identity.executable, &binary) == 0 {
                guard binary.st_mode & S_IFMT == S_IFREG, [getuid(), 0].contains(binary.st_uid),
                      FileManager.default.isExecutableFile(atPath: identity.executable) else { return nil }
                path = identity.executable
            } else if errno != ENOENT { return nil }
        } else if errno != ENOENT { return nil }
        let unlinked = path == nil
        if unlinked, isCodex(before) { path = whenUnlinked() }
        guard let path, let after = info(), !unlinked || isCodex(after),
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec, sameOriginal() else { return nil }
        return path
    }
    public static func connectedHome(pid: Int32, hints: [String], peerPID: Int32? = nil) -> String? {
        let paths = connectedSocketPaths(pid: pid, peerPID: peerPID)
        guard !paths.isEmpty else { return nil }
        var matches = Set<String>()
        for hint in hints where hint.hasPrefix("/") {
            let home = URL(fileURLWithPath: hint).standardizedFileURL.resolvingSymlinksInPath()
            let socket = home.appendingPathComponent("app-server-control/app-server-control.sock")
            var link = stat()
            guard lstat(socket.path, &link) == 0, link.st_uid == getuid(),
                  [mode_t(S_IFSOCK), mode_t(S_IFLNK)].contains(link.st_mode & S_IFMT) else { continue }
            let target = socket.resolvingSymlinksInPath().path
            var info = stat()
            guard lstat(target, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK,
                  paths.contains(target) else { continue }
            matches.insert(home.path)
        }
        return matches.count == 1 ? matches.first : nil
    }
    private struct UnixConnection {let socket:UInt64,peer:UInt64,path:String?}
    private static func connectedSocketPaths(pid:Int32,peerPID:Int32?) -> Set<String> {
        let clients=connections(pid:pid)
        var peers:[UInt64:UInt64]?
        if let peerPID {
            var owner=proc_bsdinfo()
            let size=Int32(MemoryLayout<proc_bsdinfo>.size)
            guard peerPID>0,proc_pidinfo(peerPID,PROC_PIDTBSDINFO,0,&owner,size)==size,owner.pbi_uid==getuid() else{return []}
            peers=[:]
            for value in connections(pid:peerPID) {peers?[value.socket]=value.peer}
        }
        return Set(clients.compactMap { value in
            guard let path=value.path,peers == nil || peers?[value.peer]==value.socket else{return nil}
            return path
        })
    }
    private static func connections(pid: Int32) -> [UnixConnection] {
        let required = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        let entrySize = MemoryLayout<proc_fdinfo>.size
        guard required > 0, required <= 131_072 else { return [] }
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(required) / entrySize + 16)
        let count = entries.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var sockets:[UnixConnection]=[]
        for entry in entries.prefix(Int(count) / entrySize) where entry.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, Int32(entry.proc_fd), PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_family == AF_UNIX,
                  Int(info.psi.soi_state) & Int(SOI_S_ISCONNECTED) != 0,
                  Int(info.psi.soi_state) & Int(SOI_S_ISDISCONNECTED | SOI_S_ISDISCONNECTING | SOI_S_CANTSENDMORE | SOI_S_CANTRCVMORE) == 0,
                  info.psi.soi_so != 0,info.psi.soi_proto.pri_un.unsi_conn_so != 0 else { continue }
            let path: String? = withUnsafeBytes(of: info.psi.soi_proto.pri_un.unsi_caddr.ua_sun.sun_path) { bytes in
                guard bytes.first == 47, let end = bytes.firstIndex(of: 0) else { return nil }
                return String(decoding: bytes[..<end], as: UTF8.self)
            }
            sockets.append(.init(socket:info.psi.soi_so,peer:info.psi.soi_proto.pri_un.unsi_conn_so,
                path:path.map{URL(fileURLWithPath:$0).resolvingSymlinksInPath().path}))
        }
        return sockets
    }
}
