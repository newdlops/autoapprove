import Foundation

public struct SystemCommandRisk: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case persistence, security, settings, privileged, fileDeletion }
    public enum Disposition: String, Codable, Sendable { case block, hold }
    public enum Rule: String, Codable, Sendable {
        case osPath = "delete.os-path", diskErase = "delete.disk-erase"
        case home = "delete.home", workdir = "delete.workdir", repository = "delete.repository"
        case unresolved = "delete.unresolved", stdinTargets = "delete.stdin-targets", screenIncomplete = "delete.screen-incomplete"
        case systemFile = "write.system-file", preferences = "settings.preferences", configuration = "settings.system"
        case service = "persistence.service", startup = "persistence.startup", installer = "persistence.installer"
        case security = "security.access", privileged = "privilege.admin"

        var kind: Kind {
            switch self {
            case .osPath, .diskErase, .home, .workdir, .repository, .unresolved, .stdinTargets, .screenIncomplete: return .fileDeletion
            case .systemFile, .preferences, .configuration: return .settings
            case .service, .startup, .installer: return .persistence
            case .security: return .security
            case .privileged: return .privileged
            }
        }
        func reason(_ target: String) -> String {
            switch self {
            case .osPath: return "OS 동작에 필요한 경로가 삭제 대상입니다: " + target
            case .diskErase: return "디스크 또는 볼륨 전체를 지우는 명령입니다: " + target
            case .home: return "홈 또는 홈 바로 아래 폴더를 통째로 지웁니다: " + target
            case .workdir: return "작업 중인 폴더나 그 상위 폴더 또는 .git을 지웁니다: " + target
            case .repository: return "저장소 원본을 통째로 지웁니다: " + target
            case .unresolved: return "삭제 대상 경로를 확정할 수 없습니다: " + target
            case .stdinTargets: return "표준 입력에서 삭제 대상을 받습니다: " + target
            case .screenIncomplete: return "화면에서 명령 전체를 읽지 못했습니다: " + target
            case .systemFile: return "시스템 경로에 파일을 씁니다: " + target
            case .preferences, .configuration: return "Mac 전역 설정 변경"
            case .service: return "자동 실행 서비스 등록·해제 또는 실행 제어"
            case .startup: return "자동 실행 항목 또는 관리자 입력 서비스 경로 변경"
            case .installer: return "설치 스크립트가 시스템 자동 실행 경로를 변경합니다"
            case .security: return "보안 제어·계정·접근 권한 또는 관리자 승인 변경"
            case .privileged: return "sudo를 통한 관리자 권한 명령"
            }
        }
    }
    public let rule: Rule
    public let kind: Kind
    public let disposition: Disposition
    public let target: String
    public let unresolved: Bool
    public let evidence: String

    init(_ rule: Rule, target: String = "", unresolved: Bool = false) {
        self.rule = rule
        kind = rule.kind
        disposition = rule == .osPath || rule == .diskErase ? .block : .hold
        self.target = String(target.components(separatedBy: .controlCharacters).joined(separator: " ").prefix(200))
        self.unresolved = unresolved
        evidence = rule.reason(self.target)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try values.decode(Rule.self, forKey: .rule),
                  target: try values.decode(String.self, forKey: .target),
                  unresolved: try values.decode(Bool.self, forKey: .unresolved))
    }
    public var title: String {
        switch kind {
        case .fileDeletion: return "파일 삭제"
        case .persistence: return "시스템 자동 실행 변경"
        case .security: return "보안·접근 권한 변경"
        case .settings: return "시스템 설정·파일 변경"
        case .privileged: return "관리자 권한 실행"
        }
    }
    var blocksAutomatically: Bool { disposition == .block }
    public var detail: String { evidence + (blocksAutomatically ? " 요청을 차단했습니다." : " 원래 터미널에서 확인해주세요.") }
    public var alternative: String { guidance }
    var quotedTarget: String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        return target.addingPercentEncoding(withAllowedCharacters: safe) ?? ""
    }
    public var guidance: String {
        guard blocksAutomatically else { return "원래 터미널에서 사용자의 결정을 기다리세요." }
        // This sentence is submitted to the original composer. Represent the target as a
        // bounded URL path so quoting, controls and additional instructions cannot break its field.
        let path = String(quotedTarget.prefix(120))
        let subject = rule == .diskErase ? "디스크·볼륨 전체 삭제" : "OS 필수 경로 삭제"
        return "방금 요청한 \(subject)(대상 경로: \(path))를 거절했습니다. 이 요청 한 건만 거절했습니다. 대상이 의도와 다르면 정확한 경로로 다시 요청하세요."
    }
    var manualHookResponse: JSONObject {
        ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "ask", "permissionDecisionReason": detail]]
    }
    public func denial(event: String) -> JSONObject {
        Self.denial(event: event, message: title + " 요청을 AutoApprove가 거절했습니다. " + guidance)
    }
    static func denial(event: String, message: String) -> JSONObject {
        let output: JSONObject = event == "PreToolUse"
            ? ["hookEventName": event, "permissionDecision": "deny", "permissionDecisionReason": message]
            : ["hookEventName": event, "decision": ["behavior": "deny", "message": message, "interrupt": false]]
        return ["hookSpecificOutput": output]
    }

    public static func detect(_ text: String, cwd: String = "") -> SystemCommandRisk? {
        detect(text, cwd: cwd, inspectOperands: true)
    }

    static func detect(_ text: String, cwd: String, inspectOperands: Bool, verifiedCommand: String? = nil, claudeBash: Bool = false) -> SystemCommandRisk? {
        let text = text.precomposedStringWithCanonicalMapping
        var compactValue: String?
        func compact() -> String {
            if let compactValue { return compactValue }
            let value = Self.removingWhitespace(text)
            compactValue = value
            return value
        }
        let candidate = compact()
        guard riskCandidates.contains(candidate) != false,
              matches(candidate, riskCandidatePattern) else { return nil }
        let command = verifiedCommand ?? text
        var operandRisk: Self?
        if inspectOperands {
            operandRisk = GuardPaths.current.withRequestIfNeeded(cwd) {
                let patch = FileDeletionCommand.patchRisk(command, cwd: cwd)
                // System write locations are root-owned or on the sealed system volume. Without
                // sudo an unknown destination cannot be one of them, even if the text names one.
                let keepUnresolvedWrites = matches(command, #"(?i)(?:^|[\s;&|])(?:/usr/bin/|/bin/)?sudo\b"#)
                    && matches(command, protectedWritePathPattern) && matches(command, writePattern)
                let shell = FileDeletionCommand.commandRisk(command, cwd: cwd, keepUnresolvedWrites: keepUnresolvedWrites)
                if let block = [patch, shell].compactMap({ $0 }).first(where: \.blocksAutomatically) { return block }
                return shell?.kind == .fileDeletion ? patch ?? shell : shell ?? patch
            }
            if operandRisk?.blocksAutomatically == true { return operandRisk }
        }
        if isReadOnly(command) { return operandRisk }
        let services = Set(allMatches(command, #"(?i)\blaunchctl\s+(?:bootstrap|bootout|load|unload|enable|disable|kickstart|submit|setenv|unsetenv|config)\b|\bcrontab\s+|\b(?:systemctl|service)\s+(?:enable|disable|start|stop|restart)\b"#)
            .compactMap { $0.split(whereSeparator: \.isWhitespace).first.map { String($0).lowercased() } })
        // In a complete Bash command, a scheduler name inside code or a document is not the command.
        if services.contains(where: { !claudeBash || !GuardShell.isOnlyData($0, in: command) }) {
            return Self(.service, target: command)
        }
        func targetsStartup() -> Bool {
            if matches(text, protectedStartupPattern) { return true }
            var wrappedValue: String?
            if text.utf8.contains(10) {
                let wrapped = wrappedLine.replacingMatches(in: text, with: "")
                if !wrapped.utf8.elementsEqual(text.utf8) {
                    if matches(wrapped, protectedStartupPattern) { return true }
                    wrappedValue = wrapped
                }
            }
            let value = compact()
            guard !value.utf8.elementsEqual(text.utf8),
                  wrappedValue.map({ !value.utf8.elementsEqual($0.utf8) }) ?? true else { return false }
            return matches(value, protectedStartupPattern)
        }
        let computedHome = matches(command, #"(?i)(?:python[\w/.-]*|node|ruby|osascript)\s+(?:-[ce]|--eval)\b"#)
            && matches(command, #"Path\.home\(|NSHomeDirectory\(|expanduser\(|(?:HOME|home_dir|homeDirectory)"#)
            && matches(command, #"LaunchAgents|LaunchDaemons|PrivilegedHelperTools"#)
        if (computedHome || targetsStartup()), (matches(text, writePattern) || matches(compact(), #"--install|--register|write_bytes|write_text|writeFile|copyFile|등록|설치|생성|수정|삭제"#)) {
            return Self(.startup, target: command)
        }
        if matches(command, #"(?i)\b(?:spctl|csrutil|tccutil)\s+(?:(?:authenticated-root)\s+)?(?:--master-disable|--global-disable|disable|reset)\b|\b(?:security|dscl)\s+(?:add-|delete-|authorizationdb|create|passwd)|\bchmod\s+(?:-\S+\s+)*(?:777|666)\b|with\s+administrator\s+privileges"#) {
            return Self(.security, target: command)
        }
        if matches(command, #"(?i)(?:^|[\s;&|])(?:/usr/bin/|/bin/)?sudo\b"#),
           !claudeBash || !GuardShell.sudoIsOnlyData(in: command) {
            return Self(.privileged, target: command)
        }
        if matches(command, #"(?i)\bdefaults\s+(?:write|delete)\b"#), !writesProjectPlist(command, cwd: cwd) {
            return Self(.preferences, target: command)
        }
        if matches(command, #"(?i)\b(?:pmset\s+-[abcu](?:\s|$)|networksetup\s+-set[A-Za-z]+|systemsetup\s+-set[A-Za-z]+)"#) {
            return Self(.configuration, target: command)
        }
        if matches(command, #"(?i)--(?:install|register)|\binstall_[^\s]+\.py\b"#),
           let script = localScript(command, cwd: cwd),
           (matches(script, protectedStartupPattern) || (matches(script, #"Path\.home\(|NSHomeDirectory\(|expanduser\(|(?:HOME|home_dir|homeDirectory)"#) && matches(script, #"LaunchAgents|LaunchDaemons|PrivilegedHelperTools|\.config/autostart"#))),
           matches(script, writePattern) {
            return Self(.installer, target: command)
        }
        return operandRisk
    }

    /// An explicit plist path can belong to a project. Named defaults domains are user preferences.
    private static func writesProjectPlist(_ command: String, cwd: String) -> Bool {
        guard cwd.hasPrefix("/"), cwd != "/",
              command.rangeOfCharacter(from: CharacterSet(charactersIn: ";&|`$<>*?[]{}~\\\n\r")) == nil,
              let match = projectDefaults.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let capture = (1...3).compactMap({ Range(match.range(at: $0), in: command) }).first else { return false }
        let path = String(command[capture])
        guard let root = FileDeletionCommand.physicalPath(cwd), root != "/", root != NSHomeDirectory(),
              let resolved = FileDeletionCommand.physicalPath(path) else { return false }
        let file = URL(fileURLWithPath: resolved).standardizedFileURL.path
        guard file.hasPrefix(root + "/"),
              userSettingsDirectory.screenRange(in: file) == nil,
              FileDeletionCommand.pathRisk(file, cwd: cwd, literalPath: true) == nil,
              fileWriteRisk(path, cwd: cwd) == nil else { return false }
        return true
    }

    private static let wrappedLine = try! NSRegularExpression(pattern: #"\n[ \t]*"#)
    private static let userSettingsDirectory = try! NSRegularExpression(pattern: #"(?i)^/Users/[^/]+/Library/(?:Preferences|Containers|Group Containers)/"#)
    private static let scriptPath = try! NSRegularExpression(pattern: #"(?:[A-Za-z0-9_./-]+\.(?:py|sh|mjs|js))(?=\s|['\"]|$)"#)
    private static let projectDefaults = try! NSRegularExpression(pattern:
        #"^\s*(?:/usr/bin/)?defaults\s+(?:write|delete)\s+(?:"(/[^"]+\.plist)"|'(/[^']+\.plist)'|(/[^\s'"!]+\.plist))(?=\s|$)"#)

    static func mayReferenceInstaller(_ command: String) -> Bool {
        let value = command.lowercased()
        return value.contains("--install") || value.contains("--register") ||
            (value.contains("install_") && value.contains(".py"))
    }

    /// A path supplied by a file-edit tool is data. Only the destination is being written.
    static func fileWriteRisk(_ target: String, cwd: String) -> SystemCommandRisk? {
        let paths = GuardPaths.current
        for prefix in ["~", "$HOME", "${HOME}"] where target == prefix || target.hasPrefix(prefix + "/") {
            return paths.writeRisk(paths.home + target.dropFirst(prefix.count), cwd: cwd)
        }
        guard target.hasPrefix("/") || cwd.hasPrefix("/") else { return nil }
        let risk = paths.writeRisk(target, cwd: cwd)
        return risk?.unresolved == true ? nil : risk
    }

    /// In an apply_patch document only unprefixed operation headers name destinations.
    private static func editPatchRisk(_ patch: String, cwd: String) -> SystemCommandRisk? {
        var result: SystemCommandRisk?
        var update: String?
        for line in patch.components(separatedBy: .newlines) where line.hasPrefix("*** ") {
            let risk: SystemCommandRisk?
            if line.hasPrefix("*** Delete File: ") {
                update = nil
                risk = FileDeletionCommand.pathRisk(String(line.dropFirst("*** Delete File: ".count)), cwd: cwd, literalPath: true)
            } else if line.hasPrefix("*** Update File: ") {
                let path = String(line.dropFirst("*** Update File: ".count))
                update = path
                risk = fileWriteRisk(path, cwd: cwd)
            } else if line.hasPrefix("*** Move to: ") {
                let removal = FileDeletionCommand.pathRisk(update, cwd: cwd, literalPath: true)
                risk = removal ?? fileWriteRisk(String(line.dropFirst("*** Move to: ".count)), cwd: cwd)
                update = nil
            } else if line.hasPrefix("*** Add File: ") {
                update = nil
                risk = fileWriteRisk(String(line.dropFirst("*** Add File: ".count)), cwd: cwd)
            } else { continue }
            if risk?.blocksAutomatically == true { return risk }
            result = result ?? risk
        }
        return result
    }

    public static func detect(tool: String, input: JSONObject, summary: String = "", cwd: String = "") -> SystemCommandRisk? {
        if ["Read", "Glob", "Grep", "LS"].contains(tool) { return nil }
        if tool == "AskUserQuestion", AutomaticQuestionDecision.detect(input) == nil { return nil }
        return GuardPaths.current.withRequestIfNeeded(cwd) { detectToolInContext(tool: tool, input: input, summary: summary, cwd: cwd) }
    }

    private static func detectToolInContext(tool: String, input: JSONObject, summary: String, cwd: String) -> SystemCommandRisk? {
        let name = tool.lowercased().components(separatedBy: "__").last ?? tool.lowercased()
        let directory = input["workdir"] as? String ?? input["cwd"] as? String ?? cwd
        let deletesPath = name == "delete" && (input["file_path"] is String || input["path"] is String)
        if deletesPath || ["deletefile", "delete_file", "remove_file", "delete_directory", "remove_directory", "trash_file"].contains(name) {
            return FileDeletionCommand.pathRisk(input["file_path"] as? String ?? input["path"] as? String, cwd: directory, literalPath: true)
        }
        if name == "apply_patch", let patch = (input["patch"] ?? input["input"] ?? input["patchText"]) as? String {
            let document = patch.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if document.hasPrefix("*** Begin Patch\n"), document.hasSuffix("*** End Patch") {
                return editPatchRisk(document, cwd: directory)
            }
            if let risk = FileDeletionCommand.patchRisk(patch, cwd: directory) { return risk }
        }
        if let command = input["command"] as? String {
            return detect(command, cwd: directory, inspectOperands: true, claudeBash: tool == "Bash")
        }
        if ["exec_command", "run_command", "shell"].contains(name),
           let command = (input["cmd"] ?? input["CommandLine"]) as? String { return detect(command, cwd: directory) }
        if ["Write", "Edit", "MultiEdit", "write_file", "edit_file", "mcp__filesystem__write_file", "mcp__filesystem__edit_file"].contains(tool),
           let path = input["file_path"] as? String ?? input["path"] as? String {
            return fileWriteRisk(path, cwd: directory)
        }
        let encoded = (try? JSONSerialization.data(withJSONObject: input, options: [.withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        let operation = ["Write", "Edit", "MultiEdit"].contains(tool) ? "write_text " : ""
        let risk = detect(operation + encoded + "\n" + summary, cwd: cwd, inspectOperands: tool == "AskUserQuestion")
        return (risk?.kind == .fileDeletion) && tool != "AskUserQuestion" ? nil : risk
    }

    private static func removingWhitespace(_ text: String) -> String {
        let compactASCII = text.utf8.withContiguousStorageIfAvailable { bytes -> String? in
            var count = 0
            for byte in bytes {
                guard byte < 128 else { return nil }
                if byte != 32 && (byte < 9 || byte > 13) { count += 1 }
            }
            if count == 0 { return "" }
            if count == bytes.count { return text }
            return String(unsafeUninitializedCapacity: count) { output in
                var written = 0
                for byte in bytes where byte != 32 && (byte < 9 || byte > 13) {
                    output[written] = byte
                    written += 1
                }
                return written
            }
        } ?? nil
        if let compactASCII { return compactASCII }
        func legacy() -> String {
            text.filter {
                if let ascii = $0.asciiValue { return ascii != 32 && (ascii < 9 || ascii > 13) }
                return !$0.isWhitespace
            }
        }
        let native = text.isContiguousUTF8
        if native {
            let bytes = text.utf8.count
            if bytes < 32 || (bytes < 96 && text.utf16.count < 32) { return legacy() }
        } else {
            let count = text.utf16.count
            if count < 32 || count > 65_536 { return legacy() }
        }
        let source = native ? text : String(decoding: text.utf8, as: UTF8.self)
        guard source.isContiguousUTF8 else { return legacy() }
        let view = source.utf8
        var result = "", offset = 0
        var keptStart: Int?
        func append(_ end: Int) {
            guard let start = keptStart, start < end else { return }
            let lower = view.index(view.startIndex, offsetBy: start)
            let upper = view.index(view.startIndex, offsetBy: end)
            result.append(contentsOf: source[lower..<upper])
        }
        for character in source {
            let keep: Bool
            if let ascii = character.asciiValue { keep = ascii != 32 && (ascii < 9 || ascii > 13) }
            else { keep = !character.isWhitespace }
            if keep { if keptStart == nil { keptStart = offset } }
            else { append(offset); keptStart = nil }
            offset += String(character).utf8.count
        }
        append(offset)
        return result
    }

    private static let protectedStartupPattern = #"(?i)(?:(?:~|\$(?:HOME|\{HOME\}))[/\\]+Library[/\\]+(?:LaunchAgents|LaunchDaemons|StartupItems|PrivilegedHelperTools)|(?:^|[\s\"'=])(?:/Users/[^/\r\n]+)?/Library/(?:LaunchAgents|LaunchDaemons|StartupItems|PrivilegedHelperTools)|(?:^|[\s\"'=])/etc/(?:cron|systemd)|(?:~|\$(?:HOME|\{HOME\}))[/\\]+\.config[/\\]+autostart)"#
    // Unconfirmed write destinations retain the earlier review boundary. Resolved shell
    // operands are checked individually, including writes through relative symlinks.
    private static let protectedWritePathPattern = #"(?:^|[\s\"'=])(?:(?:/private)?/etc/|/System/|/Library/(?:Preferences|Security)/)"#
    private static let writePattern = #"(?i)\b(?:cp|mv|rm|install|tee|touch|mkdir|chmod|chown|ln|write_bytes|write_text|writeFile|copyFile|copyfile|copy2|copy|replace|rename|unlink|remove)\b|>>?|--install|--register|등록|설치|생성|수정|삭제"#
    private static let riskCandidateWords = [
        "launchctl", "crontab", "systemctl", "service", "launchagents", "launchdaemons", "startupitems",
        "privilegedhelpertools", "cron", "systemd", "autostart", "spctl", "csrutil", "tccutil", "security", "dscl",
        "chmod", "sudo", "defaults", "pmset", "networksetup", "systemsetup", "administratorprivileges",
        "etc/", "system/", "library/preferences/", "library/security/", "--install", "--register", "install_"
    ] + FileDeletionCommand.candidates + FileDeletionCommand.writeTools
    private static let riskCandidatePattern = "(?i)(?:" + riskCandidateWords.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")"
    private static let riskCandidates = RiskCandidateMatcher(words: riskCandidateWords)
    private static let compiledPatterns: [String: NSRegularExpression] = {
        let patterns = [
            #"(?i)\blaunchctl\s+(?:bootstrap|bootout|load|unload|enable|disable|kickstart|submit|setenv|unsetenv|config)\b|\bcrontab\s+|\b(?:systemctl|service)\s+(?:enable|disable|start|stop|restart)\b"#,
            Self.protectedStartupPattern, Self.protectedWritePathPattern, Self.writePattern, riskCandidatePattern,
            #"(?i)(?:python[\w/.-]*|node|ruby|osascript)\s+(?:-[ce]|--eval)\b"#,
            #"Path\.home\(|NSHomeDirectory\(|expanduser\(|(?:HOME|home_dir|homeDirectory)"#,
            #"LaunchAgents|LaunchDaemons|PrivilegedHelperTools"#,
            #"--install|--register|write_bytes|write_text|writeFile|copyFile|등록|설치|생성|수정|삭제"#,
            #"(?i)\b(?:spctl|csrutil|tccutil)\s+(?:(?:authenticated-root)\s+)?(?:--master-disable|--global-disable|disable|reset)\b|\b(?:security|dscl)\s+(?:add-|delete-|authorizationdb|create|passwd)|\bchmod\s+(?:-\S+\s+)*(?:777|666)\b|with\s+administrator\s+privileges"#,
            #"(?i)(?:^|[\s;&|])(?:/usr/bin/|/bin/)?sudo\b"#,
            #"(?i)\bdefaults\s+(?:write|delete)\b"#,
            #"(?i)\b(?:pmset\s+-[abcu](?:\s|$)|networksetup\s+-set[A-Za-z]+|systemsetup\s+-set[A-Za-z]+)"#,
            #"(?i)--(?:install|register)|\binstall_[^\s]+\.py\b"#,
            #"LaunchAgents|LaunchDaemons|PrivilegedHelperTools|\.config/autostart"#,
            #"[;&|`\n\r]|\$\(|[<>]"#,
            #"^(?:(?:/usr/bin/|/bin/)?(?:cat|stat|ls|head|tail)\s+|(?:/usr/bin/)?plutil\s+-(?:p|lint)\s+|(?:/bin/)?launchctl\s+(?:print|list|help)\b|(?:/usr/bin/)?(?:crontab\s+-l\b|defaults\s+read|pmset\s+-g|networksetup\s+-get|systemsetup\s+-get))"#
        ]
        var result: [String: NSRegularExpression] = [:]
        result.reserveCapacity(patterns.count)
        for pattern in patterns {
            if let expression = try? NSRegularExpression(pattern: pattern) { result[pattern] = expression }
        }
        return result
    }()

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        guard let expression = compiledPatterns[pattern] else {
            return text.range(of: pattern, options: .regularExpression) != nil
        }
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
    }
    private static func allMatches(_ text: String, _ pattern: String) -> [String] {
        guard let expression = compiledPatterns[pattern] ?? (try? NSRegularExpression(pattern: pattern)) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
    private static func isReadOnly(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !matches(value, #"[;&|`\n\r]|\$\(|[<>]"#) else { return false }
        return matches(value, #"^(?:(?:/usr/bin/|/bin/)?(?:cat|stat|ls|head|tail)\s+|(?:/usr/bin/)?plutil\s+-(?:p|lint)\s+|(?:/bin/)?launchctl\s+(?:print|list|help)\b|(?:/usr/bin/)?(?:crontab\s+-l\b|defaults\s+read|pmset\s+-g|networksetup\s+-get|systemsetup\s+-get))"#)
    }
    private static func localScript(_ command: String, cwd: String) -> String? {
        let command = command.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        guard !cwd.isEmpty, let range = scriptPath.screenRange(in: command) else { return nil }
        let path = String(command[range]), base = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardizedFileURL
        let file = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)).resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(base.path + "/"), let stream = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? stream.close() }
        guard let bytes = try? stream.read(upToCount: 131_073), bytes.count <= 131_072 else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}
