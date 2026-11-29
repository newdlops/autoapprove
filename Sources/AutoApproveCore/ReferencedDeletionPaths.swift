import Foundation

/// One classification sees a fixed list of live sessions. Directory aliases are resolved
/// lazily, only when the shell or edit parser actually identifies a deletion operand.
package final class ReferencedDeletionPaths: @unchecked Sendable {
    let requestingDirectory: String
    private let readDirectories: @Sendable () -> Set<String>
    var liveDirectories: Set<String> { readDirectories() }
    private let lock = NSLock()
    private var indexed: Index?

    package init(requestingDirectory: String, liveDirectories: @escaping @Sendable () -> Set<String>) {
        self.requestingDirectory = requestingDirectory
        self.readDirectories = liveDirectories
    }

    private struct Index {
        var home: Set<String> = []
        var request: Set<String> = []
        var working: Set<String> = []
        var ancestors: Set<String> = []
        var temporary: Set<String> = []
    }

    private func directories(in paths: GuardPaths) -> Index {
        lock.withLock {
            if let indexed { return indexed }
            func spellings(_ path: String) -> Set<String> {
                guard path.hasPrefix("/") else { return [] }
                let literal = GuardPaths.lexical(path)
                var result: Set<String> = [literal]
                if let actual = paths.fileSystem.physicalPath(path) { result.insert(GuardPaths.lexical(actual)) }
                return result
            }
            var index = Index()
            index.home = spellings(paths.home)
            index.request = spellings(requestingDirectory)
            index.working = index.request
            for path in liveDirectories { index.working.formUnion(spellings(path)) }
            for path in index.working {
                var parent = path
                while parent != "/" {
                    let next = (parent as NSString).deletingLastPathComponent
                    guard !next.isEmpty, next != parent else { break }
                    index.ancestors.insert(next)
                    parent = next
                }
            }
            for path in paths.temporaryDirectories { index.temporary.formUnion(spellings(path)) }
            indexed = index
            return index
        }
    }

    func risk(_ path: String, scope: GuardPaths.Scope, paths: GuardPaths) -> SystemCommandRisk? {
        let index = directories(in: paths)
        if index.home.contains(path) { return SystemCommandRisk(.home, target: path) }
        let parent = (path as NSString).deletingLastPathComponent
        let isMetadata = (path as NSString).lastPathComponent == ".git"
        if index.working.contains(path) {
            return scope == .conditional ? nil : SystemCommandRisk(.workdir, target: path)
        }
        if index.ancestors.contains(path) { return SystemCommandRisk(.workdir, target: path) }
        guard scope != .conditional else { return nil }
        if isMetadata && (index.working.contains(parent) || index.ancestors.contains(parent)) {
            return SystemCommandRisk(.workdir, target: path)
        }
        do {
            // A symlink operand passed to rm/unlink removes the link. Paths that actually
            // traverse a link are checked at their physical destination by GuardPaths.
            let kind = try paths.fileSystem.node(path)
            guard kind == .directory || kind == .volume else { return nil }
            if index.home.contains(parent) {
                let marker = try paths.fileSystem.node((path as NSString).appendingPathComponent(".git"))
                if marker != .file { return SystemCommandRisk(.home, target: path) }
            }
            guard scope == .item || isMetadata else { return nil }
            let root = isMetadata ? parent : path
            func inside(_ roots: Set<String>, includingRoot: Bool) -> Bool {
                roots.contains { candidate in
                    (includingRoot && candidate == root) || root.hasPrefix(candidate == "/" ? "/" : candidate + "/")
                }
            }
            guard !inside(index.temporary, includingRoot: true), !inside(index.request, includingRoot: false) else { return nil }
            if isMetadata { return SystemCommandRisk(.repository, target: path) }
            if try paths.fileSystem.node((root as NSString).appendingPathComponent(".git")) == .directory {
                return SystemCommandRisk(.repository, target: path)
            }
            return nil
        } catch {
            return SystemCommandRisk(.unresolved, target: path, unresolved: true)
        }
    }
}
