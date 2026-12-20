#if DEBUG
import Foundation
@testable import AutoApproveCore

extension ApprovalTests {
    func testCodexStatusSeparatesSignedOutFromMissing() throws {
        try expectEqual(AgentAccountServices.codexStatus("Not logged in\n",exit:0).phase,"signedOut")
        try expectEqual(AgentAccountServices.codexStatus("Warning: not sure if logged in",exit:0).phase,"unknown")
        try expectEqual(AgentAccountServices.codexStatus("Logged in using ChatGPT",exit:1).phase,"unknown")
        try expectEqual(AgentAccountServices.codexStatus("warning\nLogged in using ChatGPT",exit:0).method,"chatgpt")
        try expectEqual(AgentAccountServices.codexStatus("Logged in using an API key",exit:0).method,"api_key")
        try expectThrows(CodexServerAccountIdentity.decode([:]))
        try expectThrows(CodexServerAccountIdentity.decode(["account":["type":"chatgpt","email":" \t"]]))
        let absent=try CodexServerAccountIdentity.decode(["account":NSNull()])
        try expectFalse(absent.authenticated)
        let out=CodexInspectedLogin(identity:absent,key:nil)
        let key=CodexInspectedLogin(identity:try .decode(["account":["type":"apiKey"]]),key:nil)
        try expectEqual(CodexInspectedLogin.compare(nil,out),.unverified)
        try expectEqual(CodexInspectedLogin.compare(out,out),.signedOut)
        try expectEqual(CodexInspectedLogin.compare(key,key),.unverified)
        try expectEqual(CodexInspectedLogin.compare(out,key),.different)
        try expectEqual(CodexInspectedLogin.compare(key,out),.different)
    }

    func testCodexSavedLoginUsesOneScopedRead() throws {
        let mail="first@example.test"
        func list(_ workspace:String,_ email:String?=nil) -> JSONObject {
            var session:JSONObject=["sessionId":"session-1","userId":"user-1","isActive":true,
                                    "selectedWorkspaceAccountId":workspace]
            if let email {session["email"]=email}
            return ["activeSessionId":"session-1","sessions":[session]]
        }
        var calls=[String]()
        let saved=try CodexInspectedLogin.read(saved:true) {method,params in
            calls.append(method)
            try expectEqual(params["refreshWorkspaceMetadata"] as? Bool,false)
            return list("workspace-1",mail)
        }
        try expectEqual(calls,["accountSession/list"])
        let server=try CodexInspectedLogin.read {method,params in
            if method=="account/read" {
                try expectEqual(params["refreshToken"] as? Bool,false)
                return ["account":["type":"chatgpt","email":mail,"planType":"pro"]]
            }
            return list("workspace-1",mail)
        }
        try expectEqual(CodexInspectedLogin.compare(saved,server),.same)
        let different=try CodexInspectedLogin.read(saved:true){_,_ in list("workspace-2",mail)}
        try expectEqual(CodexInspectedLogin.compare(different,server),.different)
        let conflicting=try CodexInspectedLogin.read(saved:true){_,_ in list("workspace-1","other@example.test")}
        try expectEqual(CodexInspectedLogin.compare(conflicting,server),.unverified)
        let legacy=try CodexInspectedLogin.read(saved:true){method,_ in
            if method=="account/read" {return ["account":["type":"chatgpt","email":mail]]}
            return list("workspace-1")
        }
        try expectEqual(legacy.identity.email,mail)
        let result=CodexAccountInspection(home:"/fixture/home",identity:server.identity,savedIdentity:saved.identity,
                                          comparison:.same,connectedSessions:3).json
        try expectEqual((result["savedIdentity"] as? JSONObject)?["email"] as? String,mail)
        try expectEqual((result["identity"] as? JSONObject)?["plan"] as? String,"pro")
        let output=String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
        for secret in ["workspace-1","session-1","user-1",saved.key!] {try expectFalse(output.contains(secret))}
    }

    func testCodexLoginRejectsConflictingAccountMetadata() throws {
        let selected:JSONObject=["sessionId":"id","isActive":true,"email":"valid@example.test","userId":"user","selectedWorkspaceAccountId":"selected"]
        let list:JSONObject=["activeSessionId":"id","sessions":[selected]]
        let replies:[JSONObject]=[
            [:],["account":NSNull()],["account":["type":"apiKey"]],
            ["account":["type":"chatgpt","email":"another@example.test"]]
        ]
        for reply in replies {
            try expectThrows(CodexInspectedLogin.read {method,_ in method=="account/read" ? reply:list})
        }
        let home=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:home,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:home)}
        let before=CodexAccountInspection.loginRevision(home:home.path)
        try Data("{}".utf8).write(to:home.appendingPathComponent("auth.json"),options:.atomic)
        let after=CodexAccountInspection.loginRevision(home:home.path)
        try expect(before != after)
        try expectEqual(after,CodexAccountInspection.loginRevision(home:home.path))
    }
}
#endif
