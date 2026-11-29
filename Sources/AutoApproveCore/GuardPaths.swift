import Darwin
import Foundation

/// Paths are classified in both the caller's namespace and the filesystem's.
/// The task-local value keeps synthetic directory trees isolated in concurrent checks.
package struct GuardPaths: Sendable {
    package enum Scope: Sendable { case item, contents, conditional }
    package enum Node: Sendable { case file, directory, symlink, volume }

    package struct FileSystem: Sendable {
        package let physicalPath: @Sendable (String) -> String?
        package let node: @Sendable (String) throws -> Node?
        package let enumerate: @Sendable (String, (String) -> Bool) throws -> Void

        package init(physicalPath: @escaping @Sendable (String) -> String?,
                     node: @escaping @Sendable (String) throws -> Node?,
                     enumerate: @escaping @Sendable (String, (String) -> Bool) throws -> Void) {
            self.physicalPath = physicalPath
            self.node = node
            self.enumerate = enumerate
        }

        static let disk = FileSystem(physicalPath: { path in
            guard !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX) else { return nil }
            var prefix = path as NSString, suffix: [String] = []
            while prefix.length > 0 {
                if let resolved = realpath(prefix as String, nil) {
                    defer { free(resolved) }
                    return suffix.reversed().reduce(String(cString: resolved)) { GuardPaths.join($0, $1) }
                }
                guard errno == ENOENT || errno == ENOTDIR else { return nil }
                let parent = prefix.deletingLastPathComponent
                guard parent != prefix as String else { return nil }
                suffix.append(prefix.lastPathComponent)
                prefix = parent as NSString
            }
            return nil
        }, node: { path in
            guard !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX) else { throw POSIXError(.EINVAL) }
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            switch info.st_mode & S_IFMT {
            case S_IFLNK: return .symlink
            case S_IFDIR:
                let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isVolumeKey])
                return values.isVolume == true ? .volume : .directory
            default: return .file
            }
        }, enumerate: { path, visit in
            guard !path.utf8.contains(0), path.utf8.count < Int(PATH_MAX) else { throw POSIXError(.EINVAL) }
            guard let directory = opendir(path) else {
                if errno == ENOENT || errno == ENOTDIR { return }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { closedir(directory) }
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingUTF8: $0)
                    }
                }
                guard let name else { throw POSIXError(.EILSEQ) }
                if name != ".", name != "..", !visit(name) { break }
            }
        })
    }

    package let home: String
    package let fileSystem: FileSystem
    package let temporaryDirectories: [String]
    private(set) var references: ReferencedDeletionPaths?

    /// Bind the identity of the caller separately from the effective cwd of a tool.
    package func withSessionDirectories(requesting: String, live: @autoclosure @escaping @Sendable () -> Set<String>) -> Self {
        var result = self
        result.references = ReferencedDeletionPaths(requestingDirectory: requesting, liveDirectories: live)
        return result
    }

    func withRequestIfNeeded<T>(_ cwd: String, _ body: () throws -> T) rethrows -> T {
        if references != nil { return try body() }
        return try Self.$current.withValue(withSessionDirectories(requesting: cwd, live: []), operation: body)
    }

    package init(home: String, fileSystem: FileSystem, temporaryDirectories: [String] = Self.temporaryRoots) {
        self.home = home
        self.temporaryDirectories = temporaryDirectories
        self.fileSystem = fileSystem
    }
    package static let live = Self(home: NSHomeDirectory(), fileSystem: .disk)
    @TaskLocal package static var current = live

    static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
    static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for name in path.split(separator: "/") {
            if name == ".." { if !parts.isEmpty { parts.removeLast() } }
            else if name != "." { parts.append(name) }
        }
        return "/" + parts.joined(separator: "/")
    }

    private static let roots: Set<String> = ["/", "/private", "/users", "/volumes", "/applications"]
    private static let systemTrees = ["/system", "/library", "/usr", "/bin", "/sbin", "/dev", "/etc", "/private/etc",
                                      "/var", "/private/var", "/cores", "/boot", "/proc", "/sys", "/lib", "/lib64"]
    package static let temporaryRoots = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", "/var/folders", "/private/var/folders"]
    private static let writableChildren = ["/usr/local"]
    private static let systemWrites = ["/etc", "/private/etc", "/system", "/library/preferences", "/library/security"]
    private static let startupDirectories = ["launchagents", "launchdaemons", "startupitems", "privilegedhelpertools"]

    private static func within(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }
    private static func systemNamespace(_ absolute: String) -> String {
        let path = absolute.lowercased(), alias = "/system/volumes/data"
        if path == alias { return "/" }
        return path.hasPrefix(alias + "/") ? String(path.dropFirst(alias.count)) : path
    }
    private func protected(_ path: String, scope: Scope) -> SystemCommandRisk? {
        let p = Self.systemNamespace(path)
        let blocked: Bool
        if Self.roots.contains(p) { blocked = true }
        else if let temp = Self.temporaryRoots.first(where: { Self.within(p, $0) }) {
            blocked = p == temp && scope == .item
        } else if p.hasPrefix("/volumes/") {
            let parts = p.split(separator: "/")
            blocked = parts.count == 2 || (parts.count > 2 && ["system", "library"].contains(parts[2]))
        } else {
            blocked = !Self.writableChildren.contains(where: { p.hasPrefix($0 + "/") }) &&
                Self.systemTrees.contains(where: { Self.within(p, $0) })
        }
        if blocked { return SystemCommandRisk(.osPath, target: path) }
        if p == Self.systemNamespace(home) { return SystemCommandRisk(.home, target: path) }
        return references?.risk(path, scope: scope, paths: self)
    }

    private func writeRule(_ path: String) -> SystemCommandRisk? {
        let p = Self.systemNamespace(path), parts = p.split(separator: "/")
        let library = parts.count >= 2 && parts[0] == "users" ? "/users/" + parts[1] + "/library" : "/library"
        if Self.startupDirectories.contains(where: { Self.within(p, library + "/" + $0) }) ||
            Self.within(p, Self.systemNamespace(home) + "/.config/autostart") ||
            ["/etc/cron", "/private/etc/cron"].contains(where: p.hasPrefix) ||
            ["/etc/systemd", "/private/etc/systemd"].contains(where: { Self.within(p, $0) }) {
            return SystemCommandRisk(.startup, target: path)
        }
        return Self.systemWrites.contains(where: { Self.within(p, $0) }) ? SystemCommandRisk(.systemFile, target: path) : nil
    }

    func deleteRisk(_ target: String, cwd: String, unlinkLeaf: Bool, scope: Scope, pattern: String?) -> SystemCommandRisk? {
        assess(target, cwd: cwd, pattern: pattern, unlinksLeaf: unlinkLeaf && scope == .item) { absolute, matchedScope in
            let scope = matchedScope ?? scope
            let lexical = Self.lexical(absolute)
            let lexicalRisk = protected(lexical, scope: scope)
            if lexicalRisk?.blocksAutomatically == true { return lexicalRisk }
            do {
                let kind = try fileSystem.node(absolute)
                let unlink = unlinkLeaf && scope == .item && !absolute.hasSuffix("/") && kind == .symlink
                let physical: String?
                if unlink {
                    let file = absolute as NSString
                    physical = fileSystem.physicalPath(file.deletingLastPathComponent).map { Self.join($0, file.lastPathComponent) }
                } else {
                    physical = fileSystem.physicalPath(absolute)
                }
                guard let physical else { return SystemCommandRisk(.unresolved, target: absolute, unresolved: true) }
                let resolved = Self.lexical(physical)
                let resolvedKind = !unlink && kind == .symlink ? try fileSystem.node(resolved) : kind
                if resolvedKind == .volume {
                    return SystemCommandRisk(.osPath, target: resolved)
                }
                if resolved == lexical { return lexicalRisk }
                let physicalRisk = protected(resolved, scope: scope)
                // When both spellings identify the same protected rule, store the
                // canonical operand so the final authorization can compare the actual path.
                if let physicalRisk, physicalRisk.blocksAutomatically || (!physicalRisk.unresolved && physicalRisk.rule == lexicalRisk?.rule) {
                    return physicalRisk
                }
                return lexicalRisk ?? physicalRisk
            } catch {
                return SystemCommandRisk(.unresolved, target: absolute, unresolved: true)
            }
        }
    }

    func writeRisk(_ target: String, cwd: String, pattern: String? = nil) -> SystemCommandRisk? {
        assess(target, cwd: cwd, pattern: pattern, write: true) { absolute, _ in
            if let risk = writeRule(Self.lexical(absolute)) { return risk }
            guard let physical = fileSystem.physicalPath(absolute) else {
                return SystemCommandRisk(.systemFile, target: absolute, unresolved: true)
            }
            return writeRule(Self.lexical(physical))
        }
    }
}

extension GuardPaths {
    /// Brace expansion can produce a path that does not exist yet. Shell globs, in contrast,
    /// select actual directory entries. Neither form calls a shell or reads file contents.
    private func assess(_ target: String, cwd: String, pattern: String?, write: Bool = false, unlinksLeaf: Bool = false,
                        classify: (String, Scope?) -> SystemCommandRisk?) -> SystemCommandRisk? {
        func unknown() -> SystemCommandRisk { SystemCommandRisk(write ? .systemFile : .unresolved, target: target, unresolved: true) }
        guard !target.isEmpty, !target.utf8.contains(0), target.hasPrefix("/") || cwd.hasPrefix("/") else { return unknown() }
        let absolute = target.hasPrefix("/") ? target : Self.join(cwd, target)
        guard let pattern else { return classify(absolute, nil) }
        guard !pattern.utf8.contains(0), pattern.utf8.count <= 16384 else { return unknown() }
        let limit = 1024
        var variants = [pattern]
        var index = 0
        while index < variants.count {
            switch Self.brace(variants[index]) {
            case .literal: index += 1
            case .unsupported: return unknown()
            case .alternatives(let choices):
                guard variants.count + choices.count - 1 <= limit else { return unknown() }
                variants.replaceSubrange(index...index, with: choices)
            }
        }

        var result: SystemCommandRisk?, expanded = 0, visited = 0
        func note(_ risk: SystemCommandRisk?, aggregate: Bool = false) {
            guard let risk, result?.blocksAutomatically != true else { return }
            if result == nil || risk.blocksAutomatically || (risk.unresolved && result?.unresolved != true) ||
                (aggregate && result?.unresolved != true) { result = risk }
        }
        func walk(_ pieces: ArraySlice<Substring>, _ directory: String, trailingSlash: Bool) throws {
            guard result?.blocksAutomatically != true else { return }
            guard let first = pieces.first else {
                note(classify(trailingSlash && directory != "/" ? directory + "/" : directory, nil))
                return
            }
            let tail = pieces.dropFirst()
            let component = String(first)
            guard let glob = Self.component(component) else { note(unknown()); return }
            if !glob.active {
                try walk(tail, Self.join(directory, glob.literal), trailingSlash: trailingSlash)
                return
            }
            // The glob applies to entries *inside* this directory. Evaluate the directory
            // itself using .contents only for full coverage; never treat a literal prefix as an operand.
            var matches: [String] = [], visibleChildren = 0, matchedVisible = 0, overflow = false
            try fileSystem.enumerate(directory) { name in
                visited += 1
                if visited > 65536 { overflow = true; return false }
                if !name.hasPrefix(".") { visibleChildren += 1 }
                if fnmatch(component, name, FNM_PERIOD) == 0 {
                    if !name.hasPrefix(".") { matchedVisible += 1 }
                    expanded += 1
                    if expanded > limit { overflow = true; return false }
                    matches.append(name)
                }
                return true
            }
            if overflow {
                note(classify(directory, .contents), aggregate: true)
                // When targets can escape this directory through symlinks, its aggregate
                // classification is insufficient. Preserve a local review on incomplete scans.
                if !tail.isEmpty || !unlinksLeaf || trailingSlash || visited > 65536 { note(unknown()) }
                if !tail.isEmpty || result?.blocksAutomatically == true { return }
                // Even on overflow, a concrete protected match already observed wins over a hold.
                for match in matches {
                    note(classify(Self.join(directory, match) + (trailingSlash ? "/" : ""), nil))
                    if result?.blocksAutomatically == true { break }
                }
                return
            }
            if write, matches.isEmpty {
                // Some shells pass an unmatched pattern as a literal operand to a writer.
                note(classify(Self.join(directory, pieces.joined(separator: "/")), nil))
            }
            if !write, tail.isEmpty, component == "*" || (visibleChildren > 0 && matchedVisible == visibleChildren) {
                note(classify(directory, .contents), aggregate: true)
            }
            for match in matches {
                try walk(tail, Self.join(directory, match), trailingSlash: trailingSlash)
                if result?.blocksAutomatically == true { return }
            }
        }
        do {
            for variant in variants {
                let pieces = variant.split(separator: "/")[...]
                guard variant.hasPrefix("/") || cwd.hasPrefix("/") else { note(unknown()); continue }
                guard pieces.count <= 128 else { return unknown() }
                try walk(pieces, variant.hasPrefix("/") ? "/" : cwd, trailingSlash: variant.hasSuffix("/"))
                if result?.blocksAutomatically == true { break }
            }
        } catch { note(unknown()) }
        return result
    }

    private enum Brace { case literal, alternatives([String]), unsupported }
    private static func brace(_ pattern: String) -> Brace {
        var escaped = false, opening: String.Index?, depth = 0, commas: [String.Index] = []
        for index in pattern.indices {
            let c = pattern[index]
            if escaped { escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "{" {
                if depth == 0 { opening = index; commas.removeAll(keepingCapacity: true) }
                depth += 1
            } else if c == ",", depth == 1 { commas.append(index) }
            else if c == "}", let opening, depth > 0 {
                depth -= 1
                if depth > 0 { continue }
                let start = pattern.index(after: opening)
                if commas.isEmpty {
                    let body = pattern[start..<index]
                    if body.contains("..") || body.contains("{") { return .unsupported }
                    continue
                }
                guard commas.count < 1024 else { return .unsupported }
                var cursor = start
                let prefix = pattern[..<opening], suffix = pattern[pattern.index(after: index)...]
                return .alternatives((commas + [index]).map { end in
                    defer { cursor = pattern.index(after: end) }
                    return String(prefix) + pattern[cursor..<end] + suffix
                })
            }
        }
        return depth == 0 ? .literal : .unsupported
    }

    private static func component(_ value: String) -> (literal: String, active: Bool)? {
        var literal = "", escaped = false, active = false, previousStar = false
        for c in value {
            if escaped { literal.append(c); escaped = false; previousStar = false; continue }
            if c == "\\" { escaped = true; previousStar = false; continue }
            if c == "*" && previousStar { return nil } // recursive globbing depends on shell options
            previousStar = c == "*"
            if "*?[".contains(c) { active = true }
            literal.append(c)
        }
        return escaped ? nil : (literal, active)
    }
}
