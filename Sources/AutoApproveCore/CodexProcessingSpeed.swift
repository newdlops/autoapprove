import Foundation

public enum CodexProcessingSpeed: String, CaseIterable, Sendable {
    case standard = "default", fast = "priority", ultrafast
    public var title: String {
        switch self { case .standard: return "일반"; case .fast: return "Fast"; case .ultrafast: return "Ultrafast" }
    }
    static func normalized(_ raw: String) -> String { raw == "fast" ? "priority" : raw }
}

public struct CodexSpeedSettings: Equatable, Sendable {
    public let home: String
    public let threadID: String?
    public let model: String?
    public let tier: String?
    public let available: Set<CodexProcessingSpeed>
}

/// Uses the selected server's catalog and settings. Config writes are limited
/// to one user-layer key; a thread update carries no model or effort override.
package enum CodexSpeedControl {
    package typealias Request = (String, JSONObject) throws -> JSONObject

    package static func settings(home: String, threadID: String?, cwd: String?, expected: CodexSpeedSettings? = nil,
                         change: CodexProcessingSpeed? = nil, request: Request) throws -> CodexSpeedSettings {
        let model: String?, provider: String?
        var tier: String?
        if let id = threadID, let cwd {
            let row = try request("thread/read", ["threadId": id, "includeTurns": false])["thread"] as? JSONObject
            guard let row, row["id"] as? String == id, CodexQueueTransport.isLoadedRoot(row, cwd: cwd) else {
                throw AppError.message("선택한 Codex 대화가 현재 연결되어 있는지 확인해주세요.")
            }
            model = row["model"] as? String
            provider = row["modelProvider"] as? String
            // thread/read omits the tier on established protocol versions.
            // An attachment with no overrides reports the loaded settings.
            tier = try currentTier(id: id, row: row, request: request)
        } else {
            guard threadID == nil, let config = try request("config/read", ["includeLayers": false])["config"] as? JSONObject else {
                throw AppError.message("Codex 기본 설정을 읽지 못했습니다.")
            }
            model = config["model"] as? String
            provider = config["model_provider"] as? String
            tier = (config["service_tier"] as? String).map(CodexProcessingSpeed.normalized)
        }
        var cursor: String?, seen = Set<String>(), selected: JSONObject?
        repeat {
            var params: JSONObject = ["includeHidden": true, "limit": 100]
            if let provider { params["modelProvider"] = provider }
            if let cursor { params["cursor"] = cursor }
            let page = try request("model/list", params)
            guard let models = page["data"] as? [JSONObject] else { throw AppError.message("Codex 모델 목록을 확인하지 못했습니다.") }
            selected = models.first { item in
                if let model { return item["id"] as? String == model || item["model"] as? String == model }
                return item["isDefault"] as? Bool == true
            }
            cursor = page["nextCursor"] as? String
        } while selected == nil && cursor.map({ !$0.isEmpty && seen.insert($0).inserted }) == true
        let tiers = (selected?["serviceTiers"] as? [JSONObject])?.compactMap { $0["id"] as? String } ?? []
        let legacy = selected?["additionalSpeedTiers"] as? [String] ?? []
        var available = Set((tiers.isEmpty ? legacy : tiers).compactMap { CodexProcessingSpeed(rawValue: CodexProcessingSpeed.normalized($0)) })
        available.insert(.standard)
        let effectiveModel = model ?? selected?["model"] as? String
        if threadID == nil && tier == nil {
            tier = CodexProcessingSpeed.normalized(selected?["defaultServiceTier"] as? String ?? "default")
        }
        if let change {
            guard let expected, expected.home == home, expected.threadID == threadID, expected.model == effectiveModel else {
                throw AppError.message("선택한 대화나 모델이 바뀌었습니다. 속도를 다시 확인해주세요.")
            }
            guard available.contains(change) else { throw AppError.message("현재 모델에서 지원하는 처리 속도를 선택해주세요.") }
            if let id = threadID {
                _ = try request("thread/settings/update", ["threadId": id, "serviceTier": change.rawValue])
                if let applied = try currentTier(id: id, row: [:], request: request), applied != change.rawValue {
                    throw AppError.message("Codex에 적용된 속도가 선택한 값과 다릅니다. 다시 확인해주세요.")
                }
                tier = change.rawValue
            } else {
                let reply = try request("config/value/write", ["keyPath": "service_tier", "value": change.rawValue, "mergeStrategy": "replace"])
                let config = try request("config/read", ["includeLayers": false])["config"] as? JSONObject
                guard reply["status"] as? String == "ok", let value = config?["service_tier"] as? String,
                      CodexProcessingSpeed.normalized(value) == change.rawValue else {
                    throw AppError.message("Codex가 적용한 기본 속도를 확인하지 못했습니다. 설정을 다시 확인해주세요.")
                }
                tier = change.rawValue
            }
        }
        return .init(home: home, threadID: threadID, model: effectiveModel, tier: tier, available: available)
    }

    static func currentTier(id: String, row: JSONObject, request: Request) throws -> String? {
        if let tier = row["serviceTier"] as? String { return CodexProcessingSpeed.normalized(tier) }
        do {
            let resumed = try request("thread/resume", ["threadId": id, "excludeTurns": true])
            guard (resumed["thread"] as? JSONObject)?["id"] as? String == id else { throw AppError.message("Codex 대화가 바뀌었습니다.") }
            return CodexProcessingSpeed.normalized(resumed["serviceTier"] as? String ?? "default")
        } catch let failure as CodexControlRPCError where failure.code == -32600 && failure.reason == "no rollout found for thread id " + id {
            // The first turn materializes the rollout. The server can already
            // acknowledge a settings update on this loaded, empty conversation.
            return nil
        }
    }

    static func defaults(home: String, expected: CodexSpeedSettings?, change: CodexProcessingSpeed?) throws -> CodexSpeedSettings {
        let home = try CodexAccountTransitionTarget.canonicalHome(home)
        if CodexQueueTransport.isAvailable(home: home),
           let connection = try? CodexQueueConnection(home: home, requestScopedDeadline: true) {
            return try settings(home: home, threadID: nil, cwd: nil, expected: expected, change: change) {
                try connection.request($0, $1, classifyError: true)
            }
        }
        // New-session defaults must also be configurable before a shared daemon starts.
        let executable = try CodexBundledRuntime.bundled()?.executable
        guard let context = try CodexCLIContext.resolve(home: home, userHome: NSHomeDirectory(), executable: executable) else {
            throw AppError.message("이 로그인 홈의 설정을 읽을 Codex 실행 파일이 필요합니다.")
        }
        return try CodexAccountMetadataProcess.withConnection(context: context, home: home) { request in
            try settings(home: home, threadID: nil, cwd: nil, expected: expected, change: change, request: request)
        }
    }
}

public struct CodexSessionModelOptions: Sendable {
    public struct Model: Sendable {
        public let id: String
        public let efforts: [String]
        public let speeds: Set<CodexProcessingSpeed>
    }
    public let currentModel: String?
    public let currentEffort: String?
    public let currentSpeed: CodexProcessingSpeed?
    public let models: [Model]
    let threadID: String
    let home: String

    static func clearConnection(_ session: AgentSession, target: CodexReplyTarget) throws -> CodexQueueConnection {
        let connection = try CodexQueueConnection(home: target.home, requestScopedDeadline: true)
        guard CodexServerLocation.connectedHome(pid: session.pid, hints: [target.home], peerPID: try connection.peerProcessID()) == target.home else {
            throw AppError.message("초기화할 탭이 연결된 Codex 서버를 확인하지 못했습니다.")
        }
        return connection
    }

    package static func settingsForClear(_ target: CodexReplyTarget, cwd: String, includeTier: Bool = true,
                                         request: (String, JSONObject) throws -> JSONObject) throws -> TerminalProfileExecutionSettings {
        let row = try thread(target, cwd: cwd, request: request)
        let tier = includeTier ? try CodexSpeedControl.currentTier(id: target.threadID, row: row, request: request) : nil
        return try TerminalProfileExecutionSettings(model: row["model"] as? String,
            reasoningEffort: row["reasoningEffort"] as? String, serviceTier: tier).validated(agent: "codex")
    }

    package static func restoreAfterClear(_ target: CodexReplyTarget, cwd: String, settings: TerminalProfileExecutionSettings,
                                          request: (String, JSONObject) throws -> JSONObject) throws {
        let desired = try settings.validated(agent: "codex")
        guard !desired.isEmpty else { return }
        func matches(afterWrite: Bool) throws -> Bool {
            let current = try settingsForClear(target, cwd: cwd, includeTier: desired.serviceTier != nil, request: request)
            guard desired.model == nil || desired.model == current.model,
                  desired.reasoningEffort == nil || desired.reasoningEffort == current.reasoningEffort else { return false }
            // Only the server's exact "no rollout" reply produces a nil tier.
            // A blank thread can accept a speed before it can be read back.
            return desired.serviceTier == nil || desired.serviceTier == current.serviceTier || (afterWrite && current.serviceTier == nil)
        }
        if try matches(afterWrite: false) { return }
        var params: JSONObject = ["threadId": target.threadID]
        if let model = desired.model { params["model"] = model }
        if let effort = desired.reasoningEffort { params["effort"] = effort }
        if let tier = desired.serviceTier { params["serviceTier"] = tier }
        _ = try request("thread/settings/update", params)
        guard try matches(afterWrite: true) else {
            throw AppError.message("새 Codex 대화에서 모델·추론 수준·처리 속도 적용을 확인하지 못했습니다.")
        }
    }

    static func thread(_ target: CodexReplyTarget, cwd: String, connection: CodexQueueConnection) throws -> JSONObject {
        try thread(target, cwd: cwd) { try connection.request($0, $1) }
    }

    private static func thread(_ target: CodexReplyTarget, cwd: String, request: (String, JSONObject) throws -> JSONObject) throws -> JSONObject {
        let result = try request("thread/read", ["threadId": target.threadID, "includeTurns": false])
        guard let row = result["thread"] as? JSONObject, row["id"] as? String == target.threadID,
              CodexQueueTransport.isLoadedRoot(row, cwd: cwd) else { throw AppError.message("원래 대화의 연결을 확인해주세요.") }
        return row
    }

    static func read(_ target: CodexReplyTarget, cwd: String, connection: CodexQueueConnection, includeSpeed: Bool = true) throws -> Self {
        let row = try thread(target, cwd: cwd, connection: connection)
        var params: JSONObject = ["limit": 100]
        if let provider = row["modelProvider"] as? String { params["modelProvider"] = provider }
        var models = [Model](), cursors = Set<String>()
        repeat {
            let page = try connection.request("model/list", params)
            guard let items = page["data"] as? [JSONObject] else { throw AppError.message("모델 목록을 읽지 못했습니다.") }
            for item in items {
                guard let id = item["model"] as? String ?? item["id"] as? String else { continue }
                let efforts = (item["supportedReasoningEfforts"] as? [JSONObject])?.compactMap { $0["reasoningEffort"] as? String } ?? []
                let tiers = (item["serviceTiers"] as? [JSONObject])?.compactMap { $0["id"] as? String } ?? []
                let legacy = item["additionalSpeedTiers"] as? [String] ?? []
                let speeds = Set((tiers.isEmpty ? legacy : tiers).compactMap { CodexProcessingSpeed(rawValue: CodexProcessingSpeed.normalized($0)) }).union([.standard])
                models.append(.init(id: id, efforts: efforts, speeds: speeds))
            }
            guard let cursor = page["nextCursor"] as? String, !cursor.isEmpty, cursors.insert(cursor).inserted else { break }
            params["cursor"] = cursor
        } while true
        let tier = includeSpeed ? try? CodexSpeedControl.currentTier(id: target.threadID, row: row) {
            try connection.request($0, $1, classifyError: true)
        } : nil
        return .init(currentModel: row["model"] as? String, currentEffort: row["reasoningEffort"] as? String, currentSpeed: tier.flatMap(CodexProcessingSpeed.init(rawValue:)), models: models, threadID: target.threadID, home: target.home)
    }
}
