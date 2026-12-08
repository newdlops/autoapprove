import Foundation

/// Lexical information needed to inspect paths. Substitutions are never executed.
struct GuardShellWord {
    enum Part {
        case text(String, pattern: String)
        case expansion(String, split: Bool)
    }
    @TaskLocal static var rebound: Set<String> = []
    /// Literal values assigned earlier in the same shell source. Only names proven to be
    /// bound once, outside subshells, functions and compound commands, are present.
    @TaskLocal static var variables: [String: String] = [:]
    /// When set, every unknown expansion is replaced with this value. Used to ask whether
    /// an unresolvable operand could name a protected path, never to authorize one.
    @TaskLocal static var speculative: String?
    /// Variables whose value is a glob pattern (a `for` item such as `*.pyc`). Quoting
    /// does not protect them: each value the loop takes is an existing matching name.
    @TaskLocal static var patternVariables: [String: String] = [:]
    var text = ""
    var parts: [Part] = []
    var hasPattern = false
    var quoted = false
    var unterminatedQuote = false

    init() {}
    init(literal: String) { appendText(literal, pattern: Self.escapePattern(literal)) }

    static func escapePattern(_ text: String) -> String {
        var result = ""
        for ch in text {
            if #"\*?[]{},"#.contains(ch) { result.append("\\") }
            result.append(ch)
        }
        return result
    }

    mutating func appendText(_ value: String, pattern: String) {
        text += value
        parts.append(.text(value, pattern: pattern))
    }
    mutating func appendExpansion(_ value: String, split: Bool = false) {
        text += value
        parts.append(.expansion(value, split: split))
    }
    /// Options such as --target-directory= can contain an expanded or globbed operand.
    func removingOptionPrefix(_ prefix: String) -> Self {
        var result = self
        result.text = String(text.dropFirst(prefix.count))
        if case .text(let value, let pattern) = result.parts.first, value.hasPrefix(prefix), pattern.hasPrefix(prefix) {
            result.parts[0] = .text(String(value.dropFirst(prefix.count)), pattern: String(pattern.dropFirst(prefix.count)))
        } else {
            // A quoted or concatenated option prefix cannot be separated reliably here.
            result.parts = [.expansion(text, split: false)]
        }
        return result
    }

    /// `$NAME` or `${NAME}` without operators.
    static func variableName(_ expansion: String) -> String? {
        var body = Substring(expansion)
        guard body.first == "$" else { return nil }
        body = body.dropFirst()
        if body.first == "{" {
            guard body.last == "}" else { return nil }
            body = body.dropFirst().dropLast()
        }
        guard let first = body.first, first == "_" || (first.isASCII && first.isLetter),
              body.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else { return nil }
        return String(body)
    }

    func resolve(cwd: String) -> (text: String, pattern: String?)? {
        var value = "", pattern = "", globbing = hasPattern
        for part in parts {
            switch part {
            case .text(let text, let glob):
                value += text
                pattern += glob
            case .expansion(let expansion, let split):
                let replacement: String
                var assigned = false
                switch expansion {
                case "~", "$HOME", "${HOME}":
                    guard !Self.rebound.contains("HOME") else { return nil }; replacement = GuardPaths.current.home
                case "$PWD", "${PWD}":
                    guard !Self.rebound.contains("PWD") else { return nil }; replacement = cwd
                default:
                    if let name = Self.variableName(expansion), let known = Self.variables[name] {
                        if let glob = Self.patternVariables[name] {
                            value += known; pattern += glob; globbing = true
                            continue
                        }
                        replacement = known; assigned = true
                    } else if let guess = Self.speculative {
                        replacement = guess; assigned = true
                    } else { return nil }
                }
                guard assigned || !replacement.isEmpty else { return nil }
                // An unquoted value is split into words and then globbed by the shell.
                if split, replacement.contains(where: \.isWhitespace) { return nil }
                value += replacement
                if split, replacement.contains(where: { "*?[".contains($0) }) {
                    // Expanded values are globbed but never brace-expanded.
                    globbing = true
                    for ch in replacement {
                        if #"\{},"#.contains(ch) { pattern.append("\\") }
                        pattern.append(ch)
                    }
                } else {
                    pattern += Self.escapePattern(replacement)
                }
            }
        }
        return (value, globbing ? pattern : nil)
    }
    var hasExpansion: Bool { parts.contains { if case .expansion = $0 { return true }; return false } }
}

extension GuardShell {
    /// Used only with the complete Bash tool input. Rendered prompts and tool
    /// descriptions do not preserve the shell's argument or heredoc boundaries.
    static func sudoIsOnlyData(in source: String, depth: Int = 0) -> Bool {
        isOnlyData("sudo", in: source, depth: depth)
    }

    /// True when every occurrence of `keyword` is text that no local command executes:
    /// arguments of text tools, a command string run on a remote host or container, or
    /// a Python program that cannot start a process.
    static func isOnlyData(_ keyword: String, in source: String, depth: Int = 0) -> Bool {
        func mentionsSudo(_ text: String) -> Bool { text.range(of: keyword, options: .caseInsensitive) != nil }
        guard depth < 8, !source.contains("<<<") else { return false }
        let parsed = commands(source)
        guard !parsed.contains(where: { command in
            command.incomplete || command.substitutions.contains(where: mentionsSudo)
        }) else { return false }

        // A shell comment has already been removed by the lexer. If data flows
        // into another command, also check its consumer (e.g. a pipe into sh).
        guard parsed.contains(where: { command in
            command.words.contains { mentionsSudo($0.text) } || command.documents.contains(where: mentionsSudo)
        }) else { return true }

        for (index, command) in parsed.enumerated() {
            // Leading NAME=value words only set variables; their substitutions were checked above.
            let words = Array(command.words.drop { word in
                guard case .text(let head, _)? = word.parts.first, let equals = head.firstIndex(of: "="), equals != head.startIndex else { return false }
                return head[..<equals].allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
            })
            guard let first = words.first else {
                guard !command.words.contains(where: { mentionsSudo($0.text) }) || command.words.allSatisfy({ !$0.hasExpansion }) else { return false }
                continue
            }
            let executable = first.text
            let name = (executable as NSString).lastPathComponent
            let python = name.range(of: #"^python(?:[23](?:\.\d+)*)?$"#, options: .regularExpression) != nil
            // A project virtualenv interpreter (.venv/bin/python) is still Python.
            guard !first.hasExpansion, executable == name || executable == "/usr/bin/" + name ||
                    executable == "/bin/" + name || executable == "/opt/homebrew/bin/" + name ||
                    (python && executable.hasSuffix("/bin/" + name)) else { return false }
            let args = words.dropFirst().map(\.text)
            let readsPipeline = index > 0 && parsed[index - 1].end == .pipe
            func mentions(_ command: Command) -> Bool {
                command.words.contains { mentionsSudo($0.text) } || command.documents.contains(where: mentionsSudo)
            }
            if !mentions(command), !(readsPipeline && mentions(parsed[index - 1])) {
                // A stage that neither contains the text nor reads it can still run text that an
                // earlier stage stored in a file. Interpreters stay unproven, as do path
                // executables, which the executable check above already refused.
                guard !command.words.contains(where: {
                    let word = ($0.text as NSString).lastPathComponent
                    return textRunners.contains(word) || word.range(of: #"^python(?:[23](?:\.\d+)*)?$"#, options: .regularExpression) != nil
                }) else { return false }
                continue
            }
            switch name {
            case "cat", "head", "tail", "wc", "ls", "echo", "printf", "tee", "grep", "fgrep", "cd", "cut", "sort", "uniq", "tr", "jq", "sed":
                continue
            case "rg":
                guard !args.contains(where: { $0 == "--pre" || $0.hasPrefix("--pre=") }),
                      !words.contains(where: \.hasExpansion) else { return false }
            case "ssh", "gcloud", "docker":
                // The command string runs on the remote host or inside the container, except
                // options that start a local helper (ProxyCommand, LocalCommand). A local
                // consumer of the output is checked as its own pipeline stage.
                guard name == "ssh" || (name == "gcloud" && args.contains("compute") && args.contains("ssh")) ||
                        (name == "docker" && (args.first == "exec" || Array(args.prefix(2)) == ["compose", "exec"])),
                      !args.contains(where: { $0.range(of: #"(?i)proxycommand|localcommand|proxyjump"#, options: .regularExpression) != nil })
                else { return false }
            case "sh", "bash", "zsh", "dash":
                guard !readsPipeline else { return false }
                if args.count == 2, ["-c", "-lc"].contains(args[0]),
                   command.documents.isEmpty, words.last?.hasExpansion == false {
                    guard mentionsSudo(args[1]), isOnlyData(keyword, in: args[1], depth: depth + 1) else { return false }
                } else if (args.isEmpty || args == ["-s"]), command.documents.count == 1 {
                    let body = command.documents[0]
                    guard mentionsSudo(body), isOnlyData(keyword, in: body, depth: depth + 1) else { return false }
                } else { return false }
            default:
                guard !readsPipeline, name.range(of: #"^python(?:[23](?:\.\d+)*)?$"#, options: .regularExpression) != nil else { return false }
                let program: String
                if let flag = args.firstIndex(of: "-c"), flag + 1 < args.count, command.documents.isEmpty,
                   words.last?.hasExpansion == false, args[..<flag].allSatisfy({ $0 == "-I" || $0 == "-u" || $0 == "-B" }) {
                    program = args[flag + 1]
                } else if args.allSatisfy({ $0 == "-" || $0 == "-I" || $0 == "-u" || $0 == "-B" }), command.documents.count == 1 {
                    program = command.documents[0]
                } else { return false }
                guard mentionsSudo(program), pythonIsOnlyText(program, keyword: keyword) else { return false }
            }
        }
        return true
    }

    /// Commands that execute text supplied as a file, an argument or standard input.
    private static let textRunners: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "node", "ruby", "perl", "php",
                                                   "awk", "gawk", "osascript", "xargs", "parallel", "eval", "source", ".",
                                                   "exec", "sudo", "su", "env", "launchctl", "crontab", "at", "batch", "make"]

    /// Splits a Python program into its string literal contents and the remaining code.
    /// Comments are dropped. An f-string's text is also kept as code, since its
    /// replacement fields are evaluated.
    static func pythonLiterals(_ program: String) -> (strings: [String], code: String) {
        var strings: [String] = [], code = ""
        var rest = Substring(program)
        while let ch = rest.first {
            if ch == "#" { rest = rest.drop { $0 != "\n" }; continue }
            guard ch == "'" || ch == "\"" else { code.append(ch); rest.removeFirst(); continue }
            let prefix = String(code.reversed().prefix { $0.isLetter }).lowercased()
            let triple = rest.hasPrefix(String(repeating: ch, count: 3))
            let quote = triple ? String(repeating: ch, count: 3) : String(ch)
            rest = rest.dropFirst(quote.count)
            var body = ""
            while !rest.isEmpty, !rest.hasPrefix(quote) {
                let next = rest.removeFirst()
                if next == "\\", let escaped = rest.first { body.append(next); body.append(escaped); rest.removeFirst(); continue }
                if !triple, next == "\n" { break }
                body.append(next)
            }
            if rest.hasPrefix(quote) { rest = rest.dropFirst(quote.count) }
            strings.append(body)
            code += prefix.contains("f") ? " (" + body + ") " : " '' "
        }
        return (strings, code)
    }

    /// Modules without an API that starts a process or loads arbitrary code.
    private static let pythonTextModules: Set<String> = [
        "pathlib", "re", "json", "sys", "textwrap", "difflib", "collections", "itertools", "datetime", "math",
        "string", "unicodedata", "csv", "base64", "hashlib", "glob", "fnmatch", "io", "typing", "dataclasses",
        "functools", "random", "statistics", "decimal", "fractions", "copy", "pprint", "html", "zoneinfo", "time",
        "os.path", "urllib.parse", "operator", "enum", "bisect", "heapq", "struct", "zlib", "gzip", "shlex"
    ]
    private static let pythonImport = try! NSRegularExpression(pattern: #"(?m)^\s*(?:from\s+([\w.]+)\s+import\s+([\w.,\s()]+)|import\s+([\w.,\s]+))"#)
    private static let pythonDynamic = try! NSRegularExpression(pattern:
        #"\b(?:exec|eval|compile|__import__|getattr|setattr|globals|locals|vars|modules|system|popen|spawn\w*|fork\w*|breakpoint|input|open_code)\b|\.__\w+"#)

    /// True when the program cannot start a process: it imports only text modules and
    /// uses no dynamic lookup that could reach another module.
    private static func pythonCannotLaunch(_ code: String) -> Bool {
        let range = NSRange(code.startIndex..., in: code)
        guard pythonDynamic.firstMatch(in: code, range: range) == nil else { return false }
        for match in pythonImport.matches(in: code, range: range) {
            if let module = Range(match.range(at: 1), in: code).map({ String(code[$0]) }) {
                var names = Range(match.range(at: 2), in: code).map { code[$0].split(whereSeparator: { ",() \n\t".contains($0) }).map(String.init) } ?? []
                while let alias = names.firstIndex(of: "as") { names.removeSubrange(alias..<min(alias + 2, names.count)) }
                // Only `from os import path` is a text module among the os names.
                guard pythonTextModules.contains(module) || (module == "os" && names.allSatisfy { $0 == "path" }) else { return false }
            } else if let list = Range(match.range(at: 3), in: code) {
                for item in code[list].split(separator: ",") {
                    let module = item.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                    guard pythonTextModules.contains(module) else { return false }
                }
            }
        }
        return true
    }

    private static func pythonIsOnlyText(_ program: String, keyword: String) -> Bool {
        func mentionsSudo(_ text: String) -> Bool { text.range(of: keyword, options: .caseInsensitive) != nil }
        let (strings, code) = pythonLiterals(program)
        // A command line reaches a process launcher as a string. A mention only in code or
        // comments (an identifier such as celery's `crontab`) is not one.
        if !strings.contains(where: mentionsSudo) { return true }
        // Text edits (read, replace, write) of documents that mention the keyword.
        if pythonCannotLaunch(code) { return true }
        // A standalone comment can be discarded once multiline strings and
        // escaped newlines are ruled out. For actual code, prove the whole
        // snippet uses ordinary text operations: a familiar call such as print
        // could otherwise have been rebound to a process launcher elsewhere.
        guard !program.contains("'''"), !program.contains("\"\"\""), !program.contains("\\\n") else { return false }
        let lines = program.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard lines.contains(where: mentionsSudo) else { return true }
        return lines.allSatisfy { line in
            pythonTextStatement.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
    }

    private static let pythonTextStatement: NSRegularExpression = {
        let literal = #"(?:'[^'\\]*'|"[^"\\]*")"#
        let name = #"[A-Za-z_]\w*"#
        let path = #"(?:pathlib\.)?Path\(\s*"# + literal + #"\s*\)"#
        let value = "(?:" + literal + "|" + name + ")"
        let read = path + #"\.read_text\(\s*\)"#
        let expression = "(?:" + [value, read, name + #"\.(?:count|find|startswith|endswith)\(\s*"# + literal + #"\s*\)"#].joined(separator: "|") + ")"
        let statements = [
            "import pathlib", "from pathlib import Path", #"else\s*:|pass"#,
            #"(?!(?:print|Path|pathlib|__\w*)\b)"# + name + #"\s*=\s*"# + expression,
            #"print\(\s*"# + expression + #"\s*\)"#,
            #"(?:if|elif)\s+"# + value + #"\s+(?:not\s+)?in\s+"# + name + #"\s*:"#,
            path + #"\.write_text\(\s*"# + value + #"\s*\)"#
        ]
        return try! NSRegularExpression(pattern: "^(?:" + statements.joined(separator: "|") + ")$")
    }()
}

enum GuardShell {
    enum End: Equatable { case sequence, and, or, pipe, background, openGroup, closeGroup }
    struct Command {
        var words: [GuardShellWord] = []
        var outputs: [GuardShellWord] = []
        var substitutions: [String] = []
        var documents: [String] = []
        var incomplete = false
        var hadRedirect = false
        var openQuote = false
        var end = End.sequence
    }

    /// Returns the text of a nested command for recursive inspection, without
    /// evaluating it or treating its output as a known path.
    private static func nested(_ rest: inout Substring, closer: Character) -> (String, Bool) {
        let input = rest
        var quote: Character?, depth = 1, escaped = false
        while !rest.isEmpty {
            let start = rest.startIndex
            let ch = rest.removeFirst()
            if escaped { escaped = false; continue }
            if ch == "\\", quote != "'" { escaped = true; continue }
            if let open = quote {
                if ch == open { quote = nil }
                continue
            }
            if ch == closer {
                depth -= 1
                if depth == 0 { return (String(input[..<start]), true) }
            } else if ch == "'" || ch == "\"" || ch == "`" { quote = ch }
            else if closer == ")", ch == "(" { depth += 1 }
            else if closer == "}", ch == "{" { depth += 1 }
        }
        return (String(input), false)
    }

    static func commands(_ source: String, expansionsOnly: Bool = false) -> [Command] {
        enum Redirect { case input, output, descriptor, hereDocument(stripTabs: Bool) }
        var result: [Command] = [], command = Command(), word = GuardShellWord(), started = false
        var rest = source[...], quote: Character?, redirect: Redirect?
        var documents: [(command: Int, delimiter: String, stripTabs: Bool, expand: Bool)] = []
        var literal = "", pattern = ""
        func flushText() {
            if !literal.isEmpty { word.appendText(literal, pattern: pattern); literal = ""; pattern = "" }
        }
        func append(_ ch: Character, active: Bool = false) {
            started = true
            literal.append(ch)
            if !active && #"\*?[]{},"#.contains(ch) { pattern.append("\\") }
            pattern.append(ch)
            if active && "*?[{".contains(ch) { word.hasPattern = true }
        }
        func finishWord() {
            guard started else { return }
            flushText()
            switch redirect {
            case nil: command.words.append(word)
            case .output: command.outputs.append(word)
            case .descriptor:
                if word.text != "-" && (word.text.isEmpty || !word.text.allSatisfy({ $0.isASCII && $0.isNumber })) { command.outputs.append(word) }
            case .hereDocument(let stripTabs):
                documents.append((result.count, word.text, stripTabs, !word.quoted))
            case .input: break
            }
            redirect = nil
            word = GuardShellWord()
            started = false
        }
        func finish(_ end: End) {
            finishWord()
            command.incomplete = command.incomplete || redirect != nil
            command.end = end
            result.append(command)
            command = Command()
            redirect = nil
        }

        func consumeDocuments() {
            for pending in documents {
                let start = rest.startIndex
                var end = start, closed = false
                while !rest.isEmpty {
                    let line = rest.prefix { $0 != "\n" }
                    let content = pending.stripTabs ? line.drop { $0 == "\t" } : line
                    rest = rest[line.endIndex...]
                    if rest.first == "\n" { rest.removeFirst() }
                    if content == pending.delimiter { closed = true; break }
                    end = rest.startIndex
                }
                let body = String(source[start..<end])
                result[pending.command].documents.append(body)
                if pending.expand && (body.contains("$(") || body.contains("`") || body.contains("${")) {
                    result[pending.command].substitutions += commands(body, expansionsOnly: true).flatMap(\.substitutions)
                }
                if !closed { result[pending.command].incomplete = true }
            }
            documents.removeAll(keepingCapacity: true)
        }

        while let ch = rest.popFirst() {
            if ch == "\\", quote != "'" {
                if let next = rest.first {
                    if quote == "\"", !"\\\"$`\n".contains(next) { append(ch); continue }
                    rest.removeFirst()
                    if next != "\n" { word.quoted = true; append(next) }
                } else { append(ch); command.incomplete = true }
                continue
            }
            if ch == quote { quote = nil; continue }
            if quote == "'" { append(ch); continue }
            let delimiter: Bool
            if case .hereDocument = redirect { delimiter = true } else { delimiter = false }
            if !delimiter && (ch == "$" || ch == "`" || (!expansionsOnly && quote == nil && "<>".contains(ch) && rest.first == "(")) {
                var expansion = String(ch)
                if ch == "`" || rest.first == "(" || (ch == "$" && rest.first == "{") {
                    let opening = ch == "`" ? ch : rest.removeFirst()
                    let closer: Character = opening == "(" ? ")" : opening == "{" ? "}" : "`"
                    let (body, closed) = nested(&rest, closer: closer)
                    expansion += (ch == "`" ? "" : String(opening)) + body + (closed ? String(closer) : "")
                    if opening != "{" { command.substitutions.append(body) }
                    else if body.contains("$(") || body.contains("`") { command.substitutions.append(body) }
                    if !closed { command.incomplete = true }
                } else if let first = rest.first, first == "_" || first.isLetter {
                    let name = rest.prefix { $0 == "_" || $0.isLetter || $0.isNumber }
                    expansion += name
                    rest = rest.dropFirst(name.count)
                } else if let first = rest.first, first.isNumber || "@*#?-$!".contains(first) { expansion.append(rest.removeFirst()) }
                else { append(ch); continue }
                flushText()
                word.appendExpansion(expansion, split: quote == nil)
                started = true
                continue
            }
            if expansionsOnly { continue }
            if quote != nil { append(ch); continue }
            if ch == "'" || ch == "\"" { quote = ch; word.quoted = true; started = true; continue }
            if ch == "#", !started {
                rest = rest.drop { $0 != "\n" }
                continue
            }
            if ch == "~", !started {
                let name = rest.prefix { !$0.isWhitespace && !"/;&|<>".contains($0) }
                flushText()
                word.appendExpansion("~" + name)
                rest = rest.dropFirst(name.count)
                started = true
                continue
            }
            if ch == "<" || ch == ">" || (ch == "&" && rest.first == ">") {
                flushText()
                if started, ch != "&", !word.quoted, !word.text.isEmpty, word.text.allSatisfy({ $0.isASCII && $0.isNumber }) { word = GuardShellWord(); started = false }
                finishWord()
                command.hadRedirect = true
                if redirect != nil { command.incomplete = true }
                if ch == "&" { rest.removeFirst(); if rest.first == ">" { rest.removeFirst() }; redirect = .output }
                else if ch == "<" {
                    if rest.first == "<" {
                        rest.removeFirst()
                        if rest.first == "<" { rest.removeFirst(); redirect = .input }
                        else {
                            let stripTabs = rest.first == "-"
                            if stripTabs { rest.removeFirst() }
                            redirect = .hereDocument(stripTabs: stripTabs)
                        }
                    } else if rest.first == ">" { rest.removeFirst(); redirect = .output }
                    else { if rest.first == "&" { rest.removeFirst() }; redirect = .input }
                } else if rest.first == "&" { rest.removeFirst(); redirect = .descriptor }
                else {
                    if rest.first == ">" { rest.removeFirst() }
                    if rest.first == "|" || rest.first == "!" { rest.removeFirst() }
                    redirect = .output
                }
                continue
            }
            switch ch {
            case "&": if rest.first == "&" { rest.removeFirst(); finish(.and) } else { finish(.background) }
            case "|": if rest.first == "|" { rest.removeFirst(); finish(.or) } else { if rest.first == "&" { rest.removeFirst() }; finish(.pipe) }
            case ";": finish(.sequence)
            case "\n": finish(.sequence); if !documents.isEmpty { consumeDocuments() }
            case "(": finish(.openGroup)
            case ")": finish(.closeGroup)
            default:
                if ch.isWhitespace { finishWord() }
                else { append(ch, active: true) }
            }
        }
        if quote != nil {
            word.unterminatedQuote = true
            command.incomplete = true
            command.openQuote = true
        }
        finish(.sequence)
        return result
    }
}
