import Foundation

/// Values passed to --model when reopening a Claude Code or Antigravity session.
public struct SessionRestartModelChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    init?(_ id: String, name: String, agent: AgentKind) {
        guard (try? TerminalProfileExecutionSettings(model: id).validated(agent: agent.rawValue)) != nil else { return nil }
        self.id = id
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = title.isEmpty ? id : title
    }

    private static func unique(_ choices: [Self]) -> [Self] {
        var ids = Set<String>()
        return choices.filter { ids.insert($0.id).inserted }
    }

    package static func agyModels(_ output: String) -> [Self] {
        unique(output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: "\t", maxSplits: 1)
            guard columns.count == 2 else { return nil }
            return Self(String(columns[0]), name: String(columns[1]), agent: .agy)
        })
    }

    public static func loadAgy(session: AgentSession?) throws -> [Self] {
        let process = session.flatMap { target in
            (try? ProcessDiscovery.read(pid: target.pid))?.first { $0.key == target.id && $0.agent == .agy }
        }
        guard let tool = SessionRestartCommand.installedLauncher(agent: .agy, path: ProcessInfo.processInfo.environment["PATH"],
                runningExecutable: "", userHome: NSHomeDirectory()) ?? process.flatMap(ProcessEnvironment.executablePath) else { throw AppError.message("agy 실행 파일을 찾지 못했습니다.") }
        let result = try CommandRunner.run(tool, ["models"], timeout: 12, outputLimit: 256 * 1024, errorLimit: 256 * 1024,
                                           directory: FileManager.default.homeDirectoryForCurrentUser)
        let choices = agyModels(result.output)
        guard result.status == 0, !choices.isEmpty else { throw AppError.message("agy에서 모델 목록을 가져오지 못했습니다.") }
        return choices
    }

    private static let aliases = ["opus", "sonnet", "haiku", "fable"].compactMap { Self($0, name: $0.capitalized, agent: .claude) }

    public static func loadClaude(sessions: [AgentSession]) -> [Self] {
        let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let configs = Set(sessions.filter { $0.agent == .claude && $0.phase != .ended }.map { session in
            let record = (try? ProcessDiscovery.read(pid: session.pid))?.first { $0.key == session.id && $0.agent == .claude }
            if let path = record.flatMap(ProcessEnvironment.read)?["CLAUDE_CONFIG_DIR"], path.hasPrefix("/") {
                return URL(fileURLWithPath: path).appendingPathComponent(".claude.json").standardizedFileURL
            }
            return defaultDirectory.deletingLastPathComponent().appendingPathComponent(".claude.json")
        })
        let catalogs = configs.sorted { $0.path < $1.path }.map { config in
            let parent = config.deletingLastPathComponent()
            let directory = parent.path == NSHomeDirectory() ? defaultDirectory : parent
            return claudeModels(directory: directory, config: config)
        }
        guard let first = catalogs.first else { return aliases }
        let remaining = catalogs.dropFirst().map { Set($0.map(\.id)) }
        return first.filter { choice in remaining.allSatisfy { $0.contains(choice.id) } }
    }

    package static func claudeModels(directory: URL, config: URL) -> [Self] {
        func object(_ file: URL) -> [String: Any]? {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1024 * 1024,
                  let data = try? Data(contentsOf: file) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let settings = object(config)
        let extra = (settings?["additionalModelOptionsCache"] as? [[String: Any]] ?? []).compactMap { row -> Self? in
            guard let id = row["value"] as? String else { return nil }
            return Self(id, name: row["label"] as? String ?? id, agent: .claude)
        }
        var models: [Self] = []
        if let account = settings?["oauthAccount"] as? [String: Any],
           let org = (account["organizationUuid"] as? String).flatMap(UUID.init(uuidString:)) {
            let cache = directory.appendingPathComponent("cache/model-catalog")
            let files = (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let prefix = org.uuidString.lowercased() + "-"
            let matching = files.filter { $0.lastPathComponent.lowercased().hasPrefix(prefix) && $0.lastPathComponent.hasSuffix("-cc.json") }
            let newest = matching.max { a, b in
                ((try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) <
                ((try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }
            if let newest, let catalog = object(newest)?["catalog"] as? [String: Any], catalog["surface"] as? String == "cc",
               let config = catalog["config"] as? [String: Any], let rows = config["models"] as? [[String: Any]] {
                models = rows.compactMap { row in
                    guard let id = row["id"] as? String else { return nil }
                    return Self(id, name: row["name"] as? String ?? id, agent: .claude)
                }
            }
        }
        return unique(models + extra + aliases)
    }
}
