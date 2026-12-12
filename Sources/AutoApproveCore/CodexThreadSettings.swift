import Foundation

final class CodexThreadSettingsConnection {
    private var connections: [String: CodexQueueConnection] = [:]
    private var offline = Set<String>()
    private let timeout: TimeInterval

    init(timeout: TimeInterval = 8) { self.timeout = timeout }

    func server(home: String) -> CodexQueueConnection? {
        guard !offline.contains(home) else { return nil }
        if let existing = connections[home] { return existing }
        guard let connection = try? CodexQueueConnection(home: home, timeout: timeout) else {
            offline.insert(home)
            return nil
        }
        connections[home] = connection
        return connection
    }

    func read(home: String, id: String) -> JSONObject? {
        guard let connection = server(home: home) else { return nil }
        do {
            let result = try connection.request("thread/read", ["threadId": id, "includeTurns": false], classifyError: true)
            return result["thread"] as? JSONObject
        } catch {
            if !(error is CodexControlRPCError) { offline.insert(home) }
            return nil
        }
    }
}
