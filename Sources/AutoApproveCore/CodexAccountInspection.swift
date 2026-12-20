import Foundation
import Darwin

/// Observation only. This value never authorizes a reconnect or account change.
public struct CodexAccountInspection:Sendable {
    public enum Comparison:String,Sendable {case same,different,signedOut,unverified}
    public let home:String
    public let identity:CodexServerAccountIdentity?
    public let savedIdentity:CodexServerAccountIdentity?
    public let comparison:Comparison
    public let connectedSessions:Int
    public let observedAt:Date
    public let detail:String
    /// Metadata only, for a visible account panel to notice an external login.
    package static func loginRevision(home:String) -> some Equatable {
        CodexAccountIdleProbe.credentialStamp(home)
    }
    public init(home:String,identity:CodexServerAccountIdentity?=nil,savedIdentity:CodexServerAccountIdentity?=nil,
                comparison:Comparison,connectedSessions:Int,observedAt:Date=Date(),detail:String?=nil) {
        self.home=home;self.identity=identity;self.savedIdentity=savedIdentity
        self.comparison=comparison;self.connectedSessions=connectedSessions;self.observedAt=observedAt
        self.detail=detail ?? Self.message(comparison,saved:savedIdentity)
    }
    private static func message(_ value:Comparison,saved:CodexServerAccountIdentity?)->String {
        switch value {
        case .same:return "저장된 로그인과 연결 서버의 계정이 같습니다."
        case .different where saved?.authenticated == false:return "저장된 로그인이 없습니다. 브라우저에서 먼저 로그인해주세요."
        case .different:return "저장된 로그인과 연결 서버의 계정이 다릅니다. 적용하려면 재연결을 선택하세요."
        case .signedOut:return "저장된 로그인과 연결 서버가 모두 로그아웃 상태입니다."
        case .unverified:return "계정이 같은지 확인할 수 없습니다. 잠시 후 다시 확인해주세요."
        }
    }
    /// Private local IPC/CLI output, never part of the public LAN inventory.
    public var json:JSONObject {
        func display(_ identity:CodexServerAccountIdentity?) -> Any {
            guard let identity else {return NSNull()}
            var value:JSONObject=["provider":identity.provider,"authenticated":identity.authenticated]
            if let email=identity.email {value["email"]=email};if let plan=identity.plan {value["plan"]=plan}
            return value
        }
        return ["home":home,"comparison":comparison.rawValue,"connectedSessions":connectedSessions,
            "observedAt":InternetTimestamp.shared.string(from:observedAt),"detail":detail,
            "identity":display(identity),"savedIdentity":display(savedIdentity)]
    }
}

/// Keep the display fields and the stable user/workspace proof from the same
/// connection. No session IDs or workspace keys leave the comparison.
struct CodexInspectedLogin {
    let identity:CodexServerAccountIdentity
    let key:String?

    static func read(saved:Bool=false,_ request:(String,JSONObject)throws->JSONObject) throws -> Self {
        let params:JSONObject=["refreshWorkspaceMetadata":false]
        let before=try request("accountSession/list",params)
        let key=try CodexAccountTransitionLocal.account(before)
        // The short-lived helper has no warm account/read result. The active
        // session already carries the email and both IDs in one response.
        if saved,let key,let sessions=before["sessions"] as? [JSONObject],
           let active=sessions.first(where:{$0["isActive"] as? Bool==true}),
           let email=active["email"] as? String,!email.isEmpty {
            let identity=try CodexServerAccountIdentity.decode(["account":["type":"chatgpt","email":email]])
            return .init(identity:identity,key:key)
        }
        let identity=try CodexServerAccountIdentity.decode(request("account/read",["refreshToken":false]))
        try Task.checkCancellation()
        let after=try request("accountSession/list",params)
        guard try CodexAccountTransitionLocal.account(after)==key,
              (before["activeSessionId"] as? String)==(after["activeSessionId"] as? String),
              key==nil || (identity.authenticated && identity.provider=="ChatGPT") else {
            throw AppError.message("확인 중 Codex 로그인 정보가 바뀌었습니다.")
        }
        if let email=identity.email {
            for result in [before,after] {
                let session=(result["sessions"] as? [JSONObject])?.first{$0["isActive"] as? Bool==true}
                if let listed=session?["email"] as? String,!listed.isEmpty,listed.caseInsensitiveCompare(email) != .orderedSame {
                    throw AppError.message("확인 중 Codex 계정이 바뀌었습니다.")
                }
            }
        }
        return .init(identity:identity,key:key)
    }

    static func connected(home:String,compare:Bool=true) throws -> (Self,Int32) {
        var before=stat(),after=stat()
        guard let socket=CodexQueueConnection.socketPath(home:home),lstat(socket,&before)==0 else {
            throw AppError.message("선택한 로그인 그룹의 연결 서버를 확인하지 못했습니다.")
        }
        let connection=try CodexQueueConnection(home:home,timeout:4)
        let peer=try connection.peerProcessID()
        if let reported=connection.initializedHome,
           try CodexAccountTransitionTarget.canonicalHome(reported) != CodexAccountTransitionTarget.canonicalHome(home) {
            throw AppError.message("선택한 로그인 그룹과 연결 서버의 홈이 다릅니다.")
        }
        let login:Self
        if compare {login=try read {try connection.request($0,$1)}}
        else {login=try .init(identity:CodexServerAccountIdentity.decode(connection.request("account/read",["refreshToken":false])),key:nil)}
        guard try connection.peerProcessID()==peer,CodexQueueConnection.socketPath(home:home)==socket,
              lstat(socket,&after)==0,before.st_dev==after.st_dev,before.st_ino==after.st_ino else {
            throw AppError.message("계정 확인 중 연결 서버가 바뀌었습니다.")
        }
        return (login,peer)
    }

    static func compare(_ saved:Self?,_ server:Self?) -> CodexAccountInspection.Comparison {
        guard let saved,let server else{return .unverified}
        if !saved.identity.authenticated && !server.identity.authenticated {return .signedOut}
        if saved.identity.authenticated != server.identity.authenticated {return .different}
        guard let a=saved.key,let b=server.key else{return .unverified}
        if a != b {return .different}
        if let first=saved.identity.email,let second=server.identity.email,
           first.caseInsensitiveCompare(second) != .orderedSame {return .unverified}
        return .same
    }
}

public struct CodexAccountInspectionServices:Sendable {
    public var read:@Sendable(CodexAccountTransitionTarget) async throws ->CodexAccountInspection
    public init(read:@escaping @Sendable(CodexAccountTransitionTarget) async throws ->CodexAccountInspection){self.read=read}
    public static var inactive:Self {.init(read:{_ in throw AppError.message("이 실행의 읽기 전용 계정 조회 연결을 확인해주세요.")})}
    public static var live:Self {local()}
    static func local(verifyExecutable:(@Sendable (String)throws->Void)?=nil) ->Self {.init(read:{target in
        let task=Task.detached(priority:.userInitiated){try localRead(target,verifyExecutable:verifyExecutable)}
        return try await withTaskCancellationHandler(operation:{let result=try await task.value;try Task.checkCancellation();return result},onCancel:{task.cancel()})
    })}
    private static func localRead(_ target:CodexAccountTransitionTarget,verifyExecutable:(@Sendable (String)throws->Void)?) throws ->CodexAccountInspection {
        try Task.checkCancellation()
        let home=target.home
        let stamp=CodexAccountIdleProbe.credentialStamp(home)
        var saved:CodexInspectedLogin?
        do {
            let runtime=try CodexAccountRuntime(target,verifyExecutable:verifyExecutable,inspectionOnly:true)
            try runtime.validate(target)
            let value=try CodexAccountMetadataProcess.withConnection(context:runtime.context,home:home) {try CodexInspectedLogin.read(saved:true,$0)}
            try runtime.validate(target)
            saved=value
        } catch is CancellationError {throw CancellationError()}
        catch {saved=nil}
        try Task.checkCancellation()
        let server=try? CodexInspectedLogin.connected(home:home).0
        try Task.checkCancellation()
        let detail:String?
        if stamp != CodexAccountIdleProbe.credentialStamp(home) {
            saved=nil;detail="조회 중 저장된 로그인이 바뀌었습니다. 다시 확인해주세요."
        } else if server==nil,saved != nil {detail="저장된 로그인만 확인했습니다. 연결 서버를 다시 확인해주세요."}
        else if server != nil,saved==nil {detail="연결 서버만 확인했습니다. 저장된 로그인을 다시 확인해주세요."}
        else {detail=nil}
        return .init(home:home,identity:server?.identity,savedIdentity:saved?.identity,
                     comparison:CodexInspectedLogin.compare(saved,server),connectedSessions:target.witnesses.count,detail:detail)
    }
}
