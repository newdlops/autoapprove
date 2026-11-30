import Foundation

/// Lexical information needed to inspect paths. Substitutions are never executed.
struct GuardShellWord {
    enum Part {
        case text(String, pattern: String)
        case expansion(String, split: Bool)
    }
    @TaskLocal static var rebound: Set<String> = []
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

    func resolve(cwd: String) -> (text: String, pattern: String?)? {
        var value = "", pattern = ""
        for part in parts {
            switch part {
            case .text(let text, let glob):
                value += text
                if hasPattern { pattern += glob }
            case .expansion(let expansion, let split):
                let replacement: String
                switch expansion {
                case "~", "$HOME", "${HOME}":
                    guard !Self.rebound.contains("HOME") else { return nil }; replacement = GuardPaths.current.home
                case "$PWD", "${PWD}":
                    guard !Self.rebound.contains("PWD") else { return nil }; replacement = cwd
                default: return nil
                }
                guard !replacement.isEmpty else { return nil }
                if split, replacement.contains(where: { $0.isWhitespace || "*?[".contains($0) }) { return nil }
                value += replacement
                if hasPattern { pattern += Self.escapePattern(replacement) }
            }
        }
        return (value, hasPattern ? pattern : nil)
    }
    var hasExpansion: Bool { parts.contains { if case .expansion = $0 { return true }; return false } }
}

extension GuardShell {
    /// Used only with the complete Bash tool input. Rendered prompts and tool
    /// descriptions do not preserve the shell's argument or heredoc boundaries.
    static func sudoIsOnlyData(in source: String, depth: Int = 0) -> Bool {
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
            guard let first = command.words.first else { continue }
            let executable = first.text
            let name = (executable as NSString).lastPathComponent
            guard !first.hasExpansion, executable == name || executable == "/usr/bin/" + name ||
                    executable == "/bin/" + name || executable == "/opt/homebrew/bin/" + name else { return false }
            let args = command.words.dropFirst().map(\.text)
            let readsPipeline = index > 0 && parsed[index - 1].end == .pipe
            switch name {
            case "cat", "head", "tail", "wc", "ls", "echo", "printf", "tee", "grep", "fgrep", "cd":
                continue
            case "rg":
                guard !args.contains(where: { $0 == "--pre" || $0.hasPrefix("--pre=") }),
                      !command.words.contains(where: \.hasExpansion) else { return false }
            case "sh", "bash", "zsh", "dash":
                guard !readsPipeline else { return false }
                if args.count == 2, ["-c", "-lc"].contains(args[0]),
                   command.documents.isEmpty, command.words.last?.hasExpansion == false {
                    guard mentionsSudo(args[1]), sudoIsOnlyData(in: args[1], depth: depth + 1) else { return false }
                } else if (args.isEmpty || args == ["-s"]), command.documents.count == 1 {
                    let body = command.documents[0]
                    guard mentionsSudo(body), sudoIsOnlyData(in: body, depth: depth + 1) else { return false }
                } else { return false }
            default:
                guard !readsPipeline, name.range(of: #"^python(?:[23](?:\.\d+)*)?$"#, options: .regularExpression) != nil else { return false }
                let program: String
                if args.count == 2, args[0] == "-c", command.documents.isEmpty, command.words.last?.hasExpansion == false {
                    program = args[1]
                } else if (args.isEmpty || args == ["-"]), command.documents.count == 1 {
                    program = command.documents[0]
                } else { return false }
                guard mentionsSudo(program), pythonSudoIsOnlyText(program) else { return false }
            }
        }
        return true
    }

    private static func mentionsSudo(_ text: String) -> Bool {
        text.range(of: "sudo", options: .caseInsensitive) != nil
    }

    private static func pythonSudoIsOnlyText(_ program: String) -> Bool {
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
