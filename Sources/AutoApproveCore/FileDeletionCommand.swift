import Darwin
import Foundation

enum FileDeletionCommand {
    static let review = SystemCommandRisk(.unresolved, unresolved: true)
    static let candidates = ["rm", "unlink", "trash", "delete", "shred", "clean", "remove", "/dev/null", "diskutil", "newfs", "mkfs", "/dev/disk", "/dev/rdisk", "wipefs", "blkdiscard", "gpt", "dd"]

    private static func strongest(_ lhs: SystemCommandRisk?, _ rhs: SystemCommandRisk?) -> SystemCommandRisk? {
        func priority(_ risk: SystemCommandRisk) -> Int {
            if risk.blocksAutomatically { return 4 }
            if risk.kind != .fileDeletion { return 3 }
            return risk.unresolved ? 2 : 1
        }
        guard let lhs else { return rhs }
        guard let rhs else { return lhs }
        return priority(lhs) >= priority(rhs) ? lhs : rhs
    }

    static func physicalPath(_ path: String) -> String? { GuardPaths.current.fileSystem.physicalPath(path) }

    static func pathRisk(_ target: String?, cwd: String, unlinkLeaf: Bool = false, literalPath: Bool = false,
                         scope: GuardPaths.Scope = .item, pattern: String? = nil) -> SystemCommandRisk? {
        guard var target, !target.isEmpty, !target.contains("…"), !target.contains("\n") else {
            return SystemCommandRisk(target?.contains("…") == true ? .screenIncomplete : .unresolved, target: target ?? "", unresolved: true)
        }
        let paths = GuardPaths.current
        var glob = pattern
        if !literalPath {
            for (prefix, value) in [("~", paths.home), ("$HOME", paths.home), ("${HOME}", paths.home), ("$PWD", cwd), ("${PWD}", cwd)] {
                if target == prefix || target.hasPrefix(prefix + "/") {
                    guard value.hasPrefix("/") else { return SystemCommandRisk(.unresolved, target: target, unresolved: true) }
                    target = value + target.dropFirst(prefix.count)
                    break
                }
            }
            if target.contains("$") || target.contains("`") || target.hasPrefix("~") {
                return SystemCommandRisk(.unresolved, target: target, unresolved: true)
            }
            if glob == nil, target.contains(where: { "*?[{".contains($0) }) { glob = target }
        }
        return paths.deleteRisk(target, cwd: cwd, unlinkLeaf: unlinkLeaf, scope: scope, pattern: glob)
    }

    static func patchRisk(_ patch: String, cwd: String) -> SystemCommandRisk? {
        guard patch.contains("Delete File:") || patch.contains("/dev/null") || patch.contains("deleted file mode ") else { return nil }
        var oldPath: String?, deleted = false, result: SystemCommandRisk?
        for line in patch.components(separatedBy: .newlines) {
            if line.hasPrefix("diff --git ") {
                if deleted { result = strongest(result, pathRisk(oldPath, cwd: cwd, literalPath: true)) }
                let fields = line.split(separator: " ")
                oldPath = fields.count == 4 && fields[2].hasPrefix("a/") && fields[3].hasPrefix("b/") && fields[2].dropFirst(2) == fields[3].dropFirst(2) ? String(fields[2].dropFirst(2)) : nil
                deleted = false
            } else if line.hasPrefix("*** Delete File: ") {
                result = strongest(result, pathRisk(String(line.dropFirst(17)), cwd: cwd, literalPath: true))
            } else if line.hasPrefix("--- ") {
                var path = String(line.dropFirst(4).prefix { $0 != "\t" })
                if path.hasPrefix("a/") { path.removeFirst(2) }
                oldPath = path.hasPrefix("\"") ? nil : path
            } else if line == "+++ /dev/null" {
                result = strongest(result, pathRisk(oldPath, cwd: cwd, literalPath: true))
                oldPath = nil; deleted = false
            } else if line.hasPrefix("deleted file mode ") { deleted = true }
        }
        return deleted ? strongest(result, pathRisk(oldPath, cwd: cwd, literalPath: true)) : result
    }

    private typealias Word = GuardShellWord
    private static let removalTools = ["rm", "rmdir", "unlink", "trash", "shred"]
    static let writeTools = ["cp", "mv", "install", "ln", "tee", "touch", "mkdir", "chmod", "chown", "truncate", "sed", "perl", ">"]

    static func endsInOpenQuote(_ text: String) -> Bool { GuardShell.commands(text).last?.openQuote == true }
    static func endsWithOperandlessDeletion(_ text: String) -> Bool {
        guard let command = GuardShell.commands(text).last, !command.incomplete, let first = command.words.first,
              removalTools.contains((first.text as NSString).lastPathComponent) else { return false }
        return operands(command.words.dropFirst()).isEmpty
    }

    /// A delegated review needs exactly one known deletion and nothing else in the command.
    static func singleLiteralRemoval(_ source: String, cwd: String) -> String? {
        let commands = GuardShell.commands(source.trimmingCharacters(in: .whitespacesAndNewlines))
        guard commands.count == 1, let command = commands.first, !command.incomplete, !command.hadRedirect,
              command.substitutions.isEmpty, let first = command.words.first,
              ["rm","/bin/rm","rmdir","/bin/rmdir","unlink","/usr/bin/unlink"].contains(first.text) else { return nil }
        var result: String?, options = true
        for word in command.words.dropFirst() {
            guard !word.hasExpansion, !word.hasPattern else { return nil }
            if options, word.text == "--" { options = false; continue }
            if options, word.text.hasPrefix("-"), word.text != "-" {
                guard word.text.dropFirst().allSatisfy({ "rRfiIvP".contains($0) }) else { return nil }
                continue
            }
            guard result == nil, let path = word.resolve(cwd: cwd)?.text, !path.isEmpty else { return nil }
            result = path
        }
        return result
    }

    private static func operands(_ args: ArraySlice<Word>) -> [Word] {
        var afterEnd = false
        return args.filter {
            if afterEnd { return true }
            if $0.text == "--" { afterEnd = true; return false }
            return !$0.text.hasPrefix("-") || $0.text == "-"
        }
    }

    private struct Directories: Hashable {
        var current: String
        var stack: [String] = []
        var variables: [String: String] = [:]

        func evaluate<T>(_ body: () -> T) -> T { Word.$variables.withValue(variables, operation: body) }

        func after(_ command: [Word]) -> Self {
            guard let name = command.first?.text else { return self }
            var result = self
            let args = command.dropFirst().drop(while: { $0.text == "--" })
            if name == "popd" { result.current = result.stack.popLast() ?? ""; return result }
            if name == "pushd" { result.stack.append(current) }
            if args.isEmpty, name == "cd" { result.current = GuardPaths.current.home; return result }
            guard args.count == 1, let operand = evaluate({ args.first?.resolve(cwd: current) }), operand.pattern == nil,
                  !operand.text.isEmpty, !operand.text.hasPrefix("-") else { result.current = ""; return result }
            result.current = absolute(operand.text, cwd: current) ?? ""
            return result
        }

        /// Applies `NAME=value` words of an assignment-only command. A name outside
        /// `trackable`, or a value that is not a plain literal path, stays unknown.
        func assigning(_ assignments: [(name: String, word: Word)], trackable: Set<String>, failed: Bool = false) -> Self {
            var result = self
            for (name, word) in assignments {
                result.variables[name] = nil
                guard trackable.contains(name) else { continue }
                let operand = word.removingOptionPrefix(name + "=")
                if FileDeletionCommand.isFreshTemporary(operand) {
                    // A failed `mktemp` prints nothing, so the name is then empty.
                    result.variables[name] = failed ? "" : FileDeletionCommand.freshTemporaryPath
                    continue
                }
                guard let value = Word.$variables.withValue(result.variables, operation: {
                          operand.resolve(cwd: current)
                      }),
                      !value.text.contains("~"), !value.text.contains("\n") else { continue }
                result.variables[name] = value.text
            }
            return result
        }
    }

    /// Stand-in for the entry `mktemp` creates. The real name is new and unique, so
    /// removing it cannot touch existing data; `..` from it still reaches the temp root.
    static let freshTemporaryPath = "/private/tmp/autoapprove-mktemp.fresh"

    /// `$(mktemp …)` or `` `mktemp …` `` as the whole value, with nothing else in the substitution.
    private static func isFreshTemporary(_ word: Word) -> Bool {
        let parts = word.parts.filter { if case .text("", _) = $0 { return false }; return true }
        guard parts.count == 1, case .expansion(let text, _) = parts[0] else { return false }
        let body: Substring
        if text.hasPrefix("$("), text.hasSuffix(")") { body = text.dropFirst(2).dropLast() }
        else if text.count > 1, text.hasPrefix("`"), text.hasSuffix("`") { body = text.dropFirst().dropLast() }
        else { return false }
        let commands = GuardShell.commands(String(body))
        guard commands.count == 1, let command = commands.first, !command.incomplete, !command.hadRedirect,
              command.substitutions.isEmpty, command.end == .sequence, let first = command.words.first,
              !first.hasExpansion, ["mktemp", "/usr/bin/mktemp"].contains(first.text) else { return false }
        return true
    }

    private static let compoundStarts: Set<String> = ["if", "for", "while", "until", "case", "select"]
    private static let compoundEnds: Set<String> = ["fi", "done", "esac"]
    /// Builtins that can bind or rebind shell variables in ways the lexer does not model.
    private static let opaqueBinders: Set<String> = ["eval", "source", ".", "read", "readarray", "mapfile", "declare",
                                                     "typeset", "local", "readonly", "unset", "getopts", "let", "function"]

    /// `NAME=value` words at the start of a command, with the command word that follows.
    private static func leadingAssignments(_ words: [Word]) -> (assignments: [(name: String, word: Word)], rest: ArraySlice<Word>) {
        var assignments: [(name: String, word: Word)] = []
        var rest = words[...]
        while let word = rest.first, case .text(let first, _)? = word.parts.first,
              let equals = first.firstIndex(of: "="), equals != first.startIndex {
            let name = String(first[..<equals])
            guard let head = name.first, head == "_" || (head.isASCII && head.isLetter),
                  name.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else { break }
            assignments.append((name, word))
            rest = rest.dropFirst()
        }
        return (assignments, rest)
    }

    /// The assignment words of a command that only assigns (optionally through a plain `export`).
    private static func assignmentOnly(_ command: GuardShell.Command) -> [(name: String, word: Word)]? {
        var (assignments, rest) = leadingAssignments(command.words)
        if assignments.isEmpty, rest.first?.text == "export", rest.first?.quoted == false {
            rest = rest.dropFirst()
            let exported = leadingAssignments(Array(rest))
            assignments = exported.assignments
            rest = exported.rest
            // `export NAME` only marks an existing name; it does not change its value.
            guard rest.allSatisfy({ !$0.hasExpansion && $0.text.range(of: #"^[A-Za-z_]\w*$"#, options: .regularExpression) != nil }) else { return nil }
            rest = []
        }
        return assignments.isEmpty || !rest.isEmpty ? nil : assignments
    }

    /// Names bound exactly once by a plain assignment, when nothing else in the source can rebind them.
    private static func trackableVariables(_ commands: [GuardShell.Command], source: String) -> Set<String> {
        var counts: [String: Int] = [:]
        for (index, command) in commands.enumerated() {
            let (assignments, rest) = leadingAssignments(command.words)
            for (name, _) in assignments { counts[name, default: 0] += 1 }
            var words = rest
            if let first = words.first?.text {
                if opaqueBinders.contains(first) || (first == "printf" && words.contains(where: { $0.text.hasPrefix("-v") })) { return [] }
                // `name() { ... }` reaches the lexer as `name` followed by an empty `()` group.
                if command.end == .openGroup, words.count == 1, index + 1 < commands.count,
                   commands[index + 1].words.isEmpty, commands[index + 1].end == .closeGroup { return [] }
                if first == "export" {
                    words = words.dropFirst()
                    guard !words.contains(where: { $0.text.hasPrefix("-") }) else { return [] }
                    for (name, _) in leadingAssignments(Array(words)).assignments { counts[name, default: 0] += 1 }
                }
            }
            for (offset, word) in command.words.enumerated() where ["for", "select"].contains(word.text) {
                if offset + 1 < command.words.count { counts[command.words[offset + 1].text, default: 0] += 2 }
            }
        }
        if counts["IFS"] != nil || counts["CDPATH"] != nil { return [] }
        let defaults = try! NSRegularExpression(pattern: #"\$\{([A-Za-z_]\w*):?[=]"#)
        for match in defaults.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            if let range = Range(match.range(at: 1), in: source) { counts[String(source[range]), default: 0] += 2 }
        }
        return Set(counts.filter { $0.value == 1 && !["HOME", "PWD", "OLDPWD"].contains($0.key) }.keys)
    }

    private static func absolute(_ path: String, cwd: String) -> String? {
        if path.hasPrefix("/") { return path }
        guard cwd.hasPrefix("/") else { return nil }
        return (cwd as NSString).appendingPathComponent(path)
    }

    static func commandRisk(_ source: String, cwd: String, depth: Int = 0, keepUnresolvedWrites: Bool = false) -> SystemCommandRisk? {
        guard depth <= 8 else { return review }
        let commands = GuardShell.commands(source)
        // Session HOME and the tracked working directory are usable only while shell
        // code has not explicitly rebound the corresponding variable.
        var rebound = GuardShellWord.rebound
        for command in commands {
            var options = false
            for word in command.words {
                let token = word.text
                if ["export", "unset", "env", "typeset", "declare", "readonly"].contains(token) { options = true; continue }
                if options && token.hasPrefix("-") { continue }
                let name = String(token.prefix { $0 != "=" })
                if token.contains("=") || options {
                    if name == "HOME" || name == "PWD" { rebound.insert(name) }
                } else { break }
            }
        }
        // A nested script (substitution, `sh -c`, heredoc for another interpreter) starts
        // without the outer variables: only an exported value would reach a child process.
        let trackable = trackableVariables(commands, source: source)
        return GuardShellWord.$rebound.withValue(rebound) {
            GuardShellWord.$variables.withValue([:]) {
                commandRisk(commands, cwd: cwd, depth: depth, keepUnresolvedWrites: keepUnresolvedWrites, trackable: trackable)
            }
        }
    }

    private static func commandRisk(_ commands: [GuardShell.Command], cwd: String, depth: Int, keepUnresolvedWrites: Bool,
                                     trackable: Set<String>) -> SystemCommandRisk? {
        var active: Set<Directories> = [Directories(current: cwd)]
        var skippedSuccess = Set<Directories>(), skippedFailure = Set<Directories>()
        var groupStack: [Set<Directories>] = []
        var compound = 0, previousEnd = GuardShell.End.sequence
        var result: SystemCommandRisk?
        // Switching directories can succeed or fail. Bound branch growth without losing
        // the guard on relative operands in commands with many alternatives.
        func bounded(_ states: Set<Directories>) -> Set<Directories> {
            states.count > 16 ? [Directories(current: "")] : states
        }
        for command in commands {
            var success = active, failure = active
            for directory in active { directory.evaluate {
                let cwd = directory.current
                for word in command.outputs { result = strongest(result, writeRisk(word, cwd: cwd, keepUnresolved: keepUnresolvedWrites)) }
                for script in command.substitutions { result = strongest(result, commandRisk(script, cwd: cwd, depth: depth + 1, keepUnresolvedWrites: keepUnresolvedWrites)) }
                if command.incomplete, command.words.contains(where: { removalTools.contains(($0.text as NSString).lastPathComponent) }) { result = strongest(result, SystemCommandRisk(.screenIncomplete, target: command.words.last?.text ?? "", unresolved: true)) }
                result = strongest(result, classify(command.words[...], cwd: cwd, depth: depth,
                                                    keepUnresolvedWrites: keepUnresolvedWrites, documents: command.documents))
                if command.end == .pipe {
                    for document in command.documents {
                        result = strongest(result, commandRisk(document, cwd: cwd, depth: depth + 1, keepUnresolvedWrites: keepUnresolvedWrites))
                    }
                }
            } }
            let first = command.words.first?.text
            if let first, ["cd", "pushd", "popd"].contains(first) {
                success = bounded(Set(active.map { $0.after(command.words) }))
            } else if groupStack.isEmpty, compound == 0, !trackable.isEmpty, previousEnd != .pipe,
                      ![.pipe, .background, .openGroup].contains(command.end),
                      let assignments = assignmentOnly(command),
                      command.substitutions.count == assignments.filter({ isFreshTemporary($0.word.removingOptionPrefix($0.name + "=")) }).count {
                // A literal assignment cannot fail; one from `mktemp` fails with an empty value.
                success = bounded(Set(active.map { $0.assigning(assignments, trackable: trackable) }))
                failure = command.substitutions.isEmpty ? success
                    : bounded(Set(active.map { $0.assigning(assignments, trackable: trackable, failed: true) }))
            }
            if let first, compoundStarts.contains(first) { compound += 1 }
            if let first, compoundEnds.contains(first) { compound = max(0, compound - 1) }
            previousEnd = command.end
            let succeeded = bounded(success.union(skippedSuccess))
            let failed = bounded(failure.union(skippedFailure))
            switch command.end {
            case .and: active = succeeded; skippedSuccess = []; skippedFailure = failed
            case .or: active = failed; skippedSuccess = succeeded; skippedFailure = []
            case .sequence, .background, .pipe, .openGroup, .closeGroup:
                active = bounded(succeeded.union(failed)); skippedSuccess = []; skippedFailure = []
                if command.end == .openGroup { groupStack.append(active) }
                if command.end == .closeGroup, let outer = groupStack.popLast() { active = outer }
            }
        }
        return result
    }

    private static func deletionRisk(_ word: Word, cwd: String, scope: GuardPaths.Scope = .item, unlinkLeaf: Bool = false) -> SystemCommandRisk? {
        let unresolved = SystemCommandRisk(.unresolved, target: word.text, unresolved: true)
        guard let path = word.resolve(cwd: cwd), absolute(path.text, cwd: cwd) != nil || path.text.isEmpty else {
            return mayReachProtected(word, cwd: cwd, { pathRisk($0, cwd: $1, unlinkLeaf: unlinkLeaf, literalPath: true, scope: scope, pattern: $2) }) ? unresolved : nil
        }
        if path.text.isEmpty { return nil }
        return pathRisk(path.text, cwd: cwd, unlinkLeaf: unlinkLeaf, literalPath: true, scope: scope, pattern: path.pattern)
    }

    /// An operand whose value is unknown (an unset or computed variable, or a relative
    /// path after an unknown `cd`) is held only when one of the values it would take in a
    /// broken script (empty, `/`, the home folder) names a protected path. A concrete
    /// leaf such as `$TMP/out.txt` or `build` cannot reach the OS, home or a repository.
    private static func mayReachProtected(_ word: Word, cwd: String,
                                          _ assess: (String, String, String?) -> SystemCommandRisk?) -> Bool {
        let home = GuardPaths.current.home
        let directories = cwd.hasPrefix("/") ? [cwd] : ["/", home]
        for directory in directories {
            for guess in ["", "/", home] {
                // A value that splits into several words cannot be evaluated.
                guard let path = Word.$speculative.withValue(guess, operation: { word.resolve(cwd: directory) }) else { return true }
                if path.text.isEmpty { continue }
                if let risk = assess(path.text, directory, path.pattern), !risk.unresolved { return true }
            }
        }
        return false
    }

    private static func writeRisk(_ word: Word, cwd: String, keepUnresolved: Bool) -> SystemCommandRisk? {
        let unresolved = SystemCommandRisk(.systemFile, target: word.text, unresolved: true)
        guard !word.unterminatedQuote else { return keepUnresolved ? unresolved : nil }
        guard let path = word.resolve(cwd: cwd), absolute(path.text, cwd: cwd) != nil || path.text.isEmpty else {
            guard keepUnresolved else { return nil }
            return mayReachProtected(word, cwd: cwd, { GuardPaths.current.writeRisk($0, cwd: $1, pattern: $2) }) ? unresolved : nil
        }
        if path.text.isEmpty { return nil }
        let risk = GuardPaths.current.writeRisk(path.text, cwd: cwd, pattern: path.pattern)
        return risk?.unresolved == true ? (keepUnresolved ? unresolved : nil) : risk
    }

    private static func classify(_ words: ArraySlice<Word>, cwd: String, depth: Int, keepUnresolvedWrites: Bool, documents: [String] = []) -> SystemCommandRisk? {
        var args = words, directory = cwd
        func targets(_ paths: [Word], scope: GuardPaths.Scope = .item, unlinkLeaf: Bool = false) -> SystemCommandRisk? {
            paths.reduce(nil as SystemCommandRisk?) { strongest($0, deletionRisk($1, cwd: directory, scope: scope, unlinkLeaf: unlinkLeaf)) }
        }
        while let first = args.first {
            let name = (first.text as NSString).lastPathComponent.lowercased()
            args = args.dropFirst()
            switch name {
            case "rm", "rmdir", "unlink", "trash", "shred":
                let options = args.prefix { $0.text != "--" }
                guard !options.contains(where: { $0.text == "--help" || $0.text == "--version" }) else { return nil }
                return targets(operands(args), unlinkLeaf: name == "rm" || name == "unlink")
            case "diskutil":
                let destructive = ["erasedisk","erasevolume","erasedata","partitiondisk","secureerase","zerodisk","randomdisk","resetfusion","deletecontainer","deletevolume","deletevolumegroup","erase","delete","destroy"]
                return args.contains(where: { destructive.contains($0.text.lowercased()) }) ? SystemCommandRisk(.diskErase, target: args.last?.text ?? name) : nil
            case "dd":
                guard let output = args.first(where: { $0.text.hasPrefix("of=") }) else { return nil }
                guard let value = output.resolve(cwd: directory), value.pattern == nil else { return SystemCommandRisk(.unresolved, target: output.text, unresolved: true) }
                let path = String(value.text.dropFirst(3))
                if path == "/dev/null" { return nil }
                if path.hasPrefix("/dev/disk") || path.hasPrefix("/dev/rdisk") { return SystemCommandRisk(.diskErase, target: path) }
                return pathRisk(path, cwd: directory, literalPath: true)
            case "wipefs", "blkdiscard", "gpt":
                guard name != "gpt" || args.contains(where: { ["destroy","remove"].contains($0.text) }) else { return nil }
                if let target = args.first(where: { $0.text.hasPrefix("/dev/") }) { return SystemCommandRisk(.diskErase, target: target.text) }
                return args.contains(where: \.hasExpansion) ? SystemCommandRisk(.unresolved, target: args.last?.text ?? name, unresolved: true) : nil
            case "git":
                while let option = args.first, option.text.hasPrefix("-") {
                    args = args.dropFirst()
                    if ["-C","-c","--git-dir","--work-tree"].contains(option.text), let value = args.first {
                        if option.text == "-C" || option.text == "--work-tree" {
                            directory = value.resolve(cwd: directory).flatMap { $0.pattern == nil ? absolute($0.text, cwd: directory) : nil } ?? ""
                        }
                        args = args.dropFirst()
                    } else if option.text.hasPrefix("--work-tree=") {
                        directory = option.resolve(cwd: directory).flatMap { $0.pattern == nil ? absolute(String($0.text.dropFirst(12)), cwd: directory) : nil } ?? ""
                    }
                }
                guard let operation = args.first?.text else { return nil }
                args = args.dropFirst()
                if operation == "worktree", args.first?.text == "remove" { return targets(operands(args.dropFirst())) }
                guard operation == "rm" || operation == "clean" else { return nil }
                let options = args.prefix { $0.text != "--" }.map(\.text)
                if options.contains("--cached") || options.contains("--dry-run") || options.contains(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("n") }) { return nil }
                let paths = operands(args)
                return targets(paths.isEmpty ? [Word(literal: ".")] : paths, scope: operation == "clean" ? .conditional : .item)
            case "find":
                // Include all actions; one expression may contain several -exec actions or both -exec and -delete.
                // find accepts traversal options before its starting paths.
                var selected: [Word] = []
                while let option = args.first {
                    if ["-H", "-L", "-P", "-E", "-X", "-d", "-s", "-x"].contains(option.text) { args = args.dropFirst() }
                    else if option.text == "-f", args.count > 1 { selected.append(args[args.startIndex + 1]); args = args.dropFirst(2) }
                    else { break }
                }
                let roots = args.prefix { !$0.text.hasPrefix("-") && $0.text != "(" && $0.text != "!" }
                selected.append(contentsOf: roots)
                if selected.isEmpty { selected = [Word(literal: ".")] }
                let expression = args.dropFirst(roots.count)
                func matchingRoots(before action: Int) -> SystemCommandRisk? {
                    let predicateWords = Array(expression.prefix(upTo: action))
                    let predicates = predicateWords.map(\.text)
                    let filtered = predicates.contains { !["-depth", "-print", "-print0"].contains($0) }
                    var result = targets(selected, scope: filtered ? .conditional : .contents)
                    // An unknown predicate may select the starting path too. Only a simple
                    // conjunction with a proven exclusion permits skipping the item check.
                    let conjunctive = !predicates.contains { ["-o", "-or", "!", "-not", "(", ")", ","].contains($0) }
                    for root in selected {
                        let path = root.resolve(cwd: directory)
                        let excluded = conjunctive && predicates.indices.dropLast().contains { index in
                            guard let operand = predicateWords[index + 1].resolve(cwd: directory), operand.pattern == nil else { return false }
                            let value = operand.text
                            if predicates[index] == "-mindepth" { return (Int(value) ?? 0) > 0 }
                            if predicates[index] == "-name", let path, path.pattern == nil {
                                return fnmatch(value, (path.text as NSString).lastPathComponent, 0) == FNM_NOMATCH
                            }
                            return false
                        }
                        if !excluded { result = strongest(result, targets([root])) }
                    }
                    return result
                }
                var result: SystemCommandRisk?
                for deletion in expression.indices where expression[deletion].text == "-delete" {
                    result = strongest(result, matchingRoots(before: deletion))
                }
                for exec in expression.indices where ["-exec","-execdir"].contains(expression[exec].text) {
                    let action = expression.suffix(from: exec + 1).prefix { $0.text != ";" && $0.text != "+" }
                    if action.contains(where: { $0.text == "{}" }) {
                        let directRemoval = removalTools.contains((action.first?.text as NSString?)?.lastPathComponent ?? "")
                        if directRemoval { result = strongest(result, matchingRoots(before: exec)) }
                        for root in selected {
                            let base = root.resolve(cwd: directory).flatMap { $0.pattern == nil ? absolute($0.text, cwd: directory) : nil } ?? ""
                            // Direct removals of matched files are covered by the root's conditional scope.
                            // Other arguments and other actions still need their own operand checks.
                            let expanded = directRemoval ? action.filter { $0.text != "{}" } : action.map { $0.text == "{}" ? root : $0 }
                            result = strongest(result, classify(expanded[...], cwd: expression[exec].text == "-execdir" ? base : directory, depth: depth+1, keepUnresolvedWrites: keepUnresolvedWrites))
                        }
                    } else {
                        let dir = expression[exec].text == "-execdir" ? "" : directory
                        result = strongest(result, classify(action, cwd: dir, depth: depth+1, keepUnresolvedWrites: keepUnresolvedWrites))
                    }
                }
                return result
            case "sh", "bash", "zsh", "dash":
                guard let i = args.firstIndex(where: { $0.text.hasPrefix("-") && $0.text.contains("c") }), i+1 < args.endIndex else {
                    return documents.reduce(nil as SystemCommandRisk?) { strongest($0, commandRisk($1, cwd: directory, depth: depth + 1, keepUnresolvedWrites: keepUnresolvedWrites)) }
                }
                let script = args[i+1]
                let risk = commandRisk(script.text, cwd: directory, depth: depth+1, keepUnresolvedWrites: keepUnresolvedWrites)
                if script.hasExpansion, script.text.range(of: #"(?:^|[\s;/|&])(?:rm|rmdir|unlink|trash|shred|git\s+(?:rm|clean)|find\s+)"#, options: .regularExpression) != nil {
                    return strongest(risk, review)
                }
                return risk
            case "xargs":
                let command = args.drop { !removalTools.contains(($0.text as NSString).lastPathComponent) }
                return command.isEmpty ? nil : strongest(SystemCommandRisk(.stdinTargets, target: name, unresolved: true), classify(command, cwd: directory, depth: depth+1, keepUnresolvedWrites: keepUnresolvedWrites))
            case "sudo", "env", "command", "exec", "then", "elif", "else", "do", "if", "while", "until", "!", "{":
                while let option = args.first, option.text.hasPrefix("-") {
                    args = args.dropFirst()
                    if ["-u","-g","-C","-n","-I","-P"].contains(option.text), name != "sudo" || option.text != "-n" {
                        if option.text == "-C" { directory = args.first?.resolve(cwd: directory).flatMap { $0.pattern == nil ? absolute($0.text, cwd: directory) : nil } ?? "" }
                        args = args.dropFirst()
                    }
                }
            default:
                if name == "mkfs" || name.hasPrefix("mkfs.") || name == "newfs" || name.hasPrefix("newfs_") { return SystemCommandRisk(.diskErase, target: args.last?.text ?? name) }
                if first.text.contains("="), first.text.first != "=" { continue }
                let writes = writeTargets(name, args: args, cwd: directory).reduce(nil as SystemCommandRisk?) { strongest($0, writeRisk($1, cwd: directory, keepUnresolved: keepUnresolvedWrites)) }
                let flag = name.hasPrefix("python") ? "-c" : ["node","ruby","perl"].contains(name) ? "-e" : nil
                guard let flag else { return writes }
                if let i = args.firstIndex(where: { $0.text == flag }), i+1 < args.endIndex {
                    let script = args[i+1]
                    return strongest(writes, strongest(interpreterDeletion(script, cwd: directory),
                                                       interpreterWrite(script, cwd: directory, keepUnresolved: keepUnresolvedWrites)))
                }
                return documents.reduce(writes) { result, document in
                    strongest(result, interpreterWrite(Word(literal: document), cwd: directory, keepUnresolved: keepUnresolvedWrites))
                }
            }
        }
        return nil
    }

    /// Common literal interpreter writes still undergo destination checks. When an
    /// operation is opaque, the previous review boundary applies to that script.
    private static let interpreterWriters: [NSRegularExpression] = [
        #"\b(?:Path|pathlib\.Path)\(\s*(['"])([^'"\\]+)\1\s*\)\.(?:write_text|write_bytes|touch|mkdir)\s*\("#,
        #"\b(?:fs(?:\.promises)?\.)?(?:writeFile(?:Sync)?|appendFile(?:Sync)?)\(\s*(['"])([^'"\\]+)\1\s*,"#,
        #"\b(?:shutil\.(?:copy|copy2|copyfile)|(?:fs\.)?copyFile(?:Sync)?)\(\s*(?:'[^'\\]*'|"[^"\\]*")\s*,\s*(['"])([^'"\\]+)\1\s*[,)]"#,
        #"\bopen\(\s*(['"])([^'"\\]+)\1\s*,\s*['"][^'"]*[wax+][^'"]*['"]"#
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let mutatingAPI = try! NSRegularExpression(pattern:
        #"\.(?:write_text|write_bytes|writeFile(?:Sync)?|appendFile(?:Sync)?|copyFile(?:Sync)?|rename|replace)\s*\(|\bshutil\.(?:copy|copy2|copyfile)\s*\("#)

    private static func interpreterWrite(_ script: Word, cwd: String, keepUnresolved: Bool) -> SystemCommandRisk? {
        let value = script.text
        let range = NSRange(value.startIndex..., in: value)
        var result: SystemCommandRisk?, known: [NSRange] = []
        if !script.hasExpansion {
            for operation in interpreterWriters {
                for match in operation.matches(in: value, range: range) {
                    guard let path = Range(match.range(at: 2), in: value) else { continue }
                    known.append(match.range)
                    result = strongest(result, writeRisk(Word(literal: String(value[path])), cwd: cwd, keepUnresolved: keepUnresolved))
                }
            }
        }
        if keepUnresolved, mutatingAPI.matches(in: value, range: range).contains(where: { method in
            !known.contains { NSIntersectionRange($0, method.range).length > 0 }
        }) {
            result = strongest(result, SystemCommandRisk(.systemFile, target: value, unresolved: true))
        }
        return result
    }

    private static let deletionMethods = try! NSRegularExpression(pattern: #"(?i)(?:\b(?:os|fs(?:\.promises)?|File|shutil)\.(?:remove|unlink(?:Sync)?|rm(?:Sync)?|rmdir(?:Sync)?|rmtree|delete)|\.unlink)\s*\("#)
    private static func interpreterDeletion(_ word: Word, cwd: String) -> SystemCommandRisk? {
        let script = word.text
        var result: SystemCommandRisk?
        for match in deletionMethods.matches(in: script, range: NSRange(script.startIndex..., in: script)) {
            guard let method = Range(match.range, in: script) else { return review }
            let argument = script[method.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !word.hasExpansion, let delimiter = argument.first, delimiter == "'" || delimiter == "\"",
                  let end = argument.dropFirst().firstIndex(of: delimiter),
                  let next = argument[end...].dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).first,
                  next == ")" || next == "," else { result = strongest(result, SystemCommandRisk(.unresolved, target: String(argument.prefix(200)), unresolved: true)); continue }
            let path = String(argument[argument.index(after: argument.startIndex)..<end])
            result = strongest(result, path.contains("\\") ? SystemCommandRisk(.unresolved, target: path, unresolved: true) : pathRisk(path, cwd: cwd, literalPath: true))
        }
        return result
    }

    private static func writeTargets(_ name: String, args: ArraySlice<Word>, cwd: String) -> [Word] {
        guard writeTools.contains(name), name != ">" else { return [] }
        var rest = args, paths: [Word] = [], targetDirectory: Word?
        var options = true, inPlace = false, explicitScript = false, symbolicMode = false
        while let first = rest.popFirst() {
            let option = first.text
            if options && option == "--" { options = false; continue }
            guard options, option.hasPrefix("-"), option != "-" else { paths.append(first); continue }
            if ["--help","--version"].contains(option) { return [] }
            if ["cp","mv","install","ln"].contains(name) {
                if option == "-t" || option == "--target-directory" { targetDirectory = rest.popFirst(); continue }
                let prefix = option.hasPrefix("--target-directory=") ? "--target-directory=" : option.hasPrefix("-t") && option.count > 2 ? "-t" : nil
                if let prefix {
                    targetDirectory = first.removingOptionPrefix(prefix)
                    continue
                }
                if name == "install", ["-m","-o","-g","-S","-B","-G","-M","-N","-U"].contains(option) { _ = rest.popFirst() }
                if name == "cp" || name == "mv", ["-S","--suffix"].contains(option) { _ = rest.popFirst() }
            } else if name == "sed" || name == "perl" {
                if name == "sed", option == "-i" || option == "-I" {
                    inPlace = true
                    if rest.first?.text.isEmpty == true { _ = rest.popFirst() }
                } else if option.hasPrefix("-i") || name == "perl" && option.dropFirst().prefix(while: { $0.isLetter }).contains("i") { inPlace = true }
                if option == "-e" || option == "-f" || name == "perl" && option.hasSuffix("e") {
                    explicitScript = true; _ = rest.popFirst()
                } else if option.hasPrefix("-e") || option.hasPrefix("-f") { explicitScript = true }
            } else {
                let consumesValue: [String]
                switch name {
                case "touch": consumesValue = ["-r", "--reference", "-d", "--date", "-t", "-A"]
                case "mkdir": consumesValue = ["-m", "--mode"]
                case "truncate": consumesValue = ["-r", "--reference", "-s", "--size"]
                case "chown": consumesValue = ["--reference", "--from"]
                case "chmod":
                    consumesValue = ["--reference"]
                    if paths.isEmpty, option.dropFirst().allSatisfy({ "rwxXstugo,".contains($0) }) { symbolicMode = true }
                default: consumesValue = []
                }
                if consumesValue.contains(option) { _ = rest.popFirst() }
            }
        }
        switch name {
        case "sed","perl":
            guard inPlace else { return [] }
            return explicitScript ? paths : Array(paths.dropFirst())
        case "cp","ln","install","mv":
            if name == "install", args.contains(where: { $0.text == "-d" || $0.text == "--directory" }) { return paths }
            let implicitDirectory = name == "ln" && paths.count == 1
            guard let destination = targetDirectory ?? (implicitDirectory ? Word(literal: ".") : paths.last) else { return [] }
            let sources = targetDirectory != nil || implicitDirectory ? paths : Array(paths.dropLast())
            var writes = name == "mv" ? sources + [destination] : [destination]
            // Copying into a directory opens a child named for each source. Its leaf may
            // be a symlink into a protected tree even when the directory itself is ordinary.
            if !destination.unterminatedQuote, let path = destination.resolve(cwd: cwd),
               path.pattern == nil, let target = absolute(path.text, cwd: cwd) {
                let fs = GuardPaths.current.fileSystem
                let node = fs.physicalPath(target).flatMap { try? fs.node($0) }
                if targetDirectory != nil || path.text.hasSuffix("/") || node == .directory || node == .volume {
                    for source in sources {
                        if let value = source.resolve(cwd: cwd), value.pattern == nil {
                            let name = (value.text as NSString).lastPathComponent
                            if !name.isEmpty { writes.append(Word(literal: GuardPaths.join(target, name))) }
                        }
                    }
                }
            }
            return writes
        case "chmod","chown":
            return symbolicMode || args.contains(where: { $0.text.hasPrefix("--reference") }) ? paths : Array(paths.dropFirst())
        default: return paths
        }
    }
}
