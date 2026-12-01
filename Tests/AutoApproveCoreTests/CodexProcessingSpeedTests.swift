import Foundation
import AutoApproveCore

extension ApprovalTests {
    func testCodexSpeedSettingsScopes() throws {
        let id = UUID().uuidString.lowercased(), cwd = "/fixture/repository", home = "/fixture/account"
        var active = "default", future = "fast", model = "first", writes = [String]()
        func rpc(_ method: String, _ params: JSONObject) throws -> JSONObject {
            switch method {
            case "thread/read":
                return ["thread": ["id": id, "cwd": cwd, "source": "cli", "model": model, "status": ["type": "idle"]]]
            case "thread/resume":
                try expectEqual(params.count, 2)
                return ["thread": ["id": id], "serviceTier": active]
            case "model/list":
                if params["cursor"] == nil { return ["data": [], "nextCursor": "second"] }
                return ["data": [["model": model, "isDefault": true, "serviceTiers": model == "first" ? [["id": "priority"], ["id": "ultrafast"]] : [["id": "priority"]]]]]
            case "config/read": return ["config": ["service_tier": future]]
            case "config/value/write":
                try expectEqual(params["keyPath"] as? String, "service_tier")
                try expectEqual(params["mergeStrategy"] as? String, "replace")
                future = params["value"] as! String
                writes.append(method)
                return ["status": "ok"]
            case "thread/settings/update":
                try expectEqual(Set(params.keys), ["threadId", "serviceTier"])
                try expectEqual(params["threadId"] as? String, id)
                active = params["serviceTier"] as! String
                writes.append(method)
                return [:]
            default: throw AppError.message("Unexpected request " + method)
            }
        }
        func read(_ thread: String?, _ expected: CodexSpeedSettings? = nil, _ speed: CodexProcessingSpeed? = nil) throws -> CodexSpeedSettings {
            try CodexSpeedControl.settings(home: home, threadID: thread, cwd: thread == nil ? nil : cwd, expected: expected, change: speed, request: rpc)
        }
        let session = try read(id), defaults = try read(nil)
        try expectEqual(session.tier, "default"); try expectEqual(defaults.tier, "priority")
        try expectEqual(session.available, Set(CodexProcessingSpeed.allCases))
        let fast = try read(id, session, .fast)
        let ultra = try read(id, fast, .ultrafast)
        try expectEqual(ultra.tier, "ultrafast"); try expectEqual(future, "fast")
        let off = try read(nil, defaults, .standard)
        try expectEqual(off.tier, "default"); try expectEqual(active, "ultrafast")
        _ = try read(id, ultra, .standard)
        try expectEqual(active, "default")
        model = "second"
        try expectThrows(try read(id, ultra, .fast))
        let slow = try read(id)
        try expectFalse(slow.available.contains(.ultrafast))
        try expectThrows(try read(id, slow, .ultrafast))
        try expectThrows(try read(id, defaults, .standard))
        try expectEqual(writes, ["thread/settings/update", "thread/settings/update", "config/value/write", "thread/settings/update"])
    }
}
