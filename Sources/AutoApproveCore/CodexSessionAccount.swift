import Foundation

public struct CodexSessionMovePlan:Identifiable,Equatable,Sendable {
    public let id:String
    public let sourceHome:String
    public let destinationHome:String
    public let conversationCount:Int
    public let restartingSessionCount:Int
    init(_ state:CodexSessionMigrationState) {
        id=state.request.id;sourceHome=state.request.source.home
        destinationHome=state.request.destination.home;conversationCount=state.request.threads.count
        restartingSessionCount=state.request.clients.count
    }
    init(cohort:CodexCohortRestartPlan,conversationCount:Int) {
        id=cohort.id.uuidString.lowercased();sourceHome=cohort.sourceHome
        destinationHome=cohort.destinationHome;self.conversationCount=conversationCount
        restartingSessionCount=cohort.members.count
    }
}
public struct CodexSessionMoveProgress:Equatable,Sendable {
    public let detail:String
    public let complete:Bool
    public let canCancel:Bool
}
public struct CodexSessionMoveRecovery:Identifiable,Equatable,Sendable {
    public let id:String
    public let destinationHome:String
    public let conversationCount:Int
    public let detail:String
    public let canCancel:Bool
    public let canReconnect:Bool
}

public struct CodexServerAccountIdentity: Equatable, Sendable {
    public var provider: String
    public var email: String?
    public var plan: String?
    public var authenticated: Bool
    public init(provider:String,email:String?=nil,plan:String?=nil,authenticated:Bool=true) {
        self.provider=provider;self.email=email;self.plan=plan;self.authenticated=authenticated
    }
    public static func decode(_ result:JSONObject) throws -> Self {
        guard let value=result["account"] else {throw AppError.message("Codex 계정 응답이 비어 있습니다. 다시 확인해주세요.")}
        if value is NSNull {return .init(provider:"로그인되지 않음",authenticated:false)}
        guard let account=value as? JSONObject,let type=account["type"] as? String else {throw AppError.message("연결 서버의 계정 형식을 확인하지 못했습니다.")}
        func text(_ key:String) throws -> String? {
            guard let value=account[key],!(value is NSNull) else {return nil}
            guard let text=value as? String,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,text.utf8.count<=512,!text.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else {throw AppError.message("연결 서버의 계정 표시를 확인하지 못했습니다.")}
            return text
        }
        switch type {
        case "chatgpt":return try .init(provider:"ChatGPT",email:text("email"),plan:text("planType"))
        case "apiKey":return .init(provider:"API 키")
        case "amazonBedrock":return .init(provider:"Amazon Bedrock")
        default:throw AppError.message("이 연결 서버의 계정 종류는 아직 표시할 수 없습니다.")
        }
    }
    static func read(home:String) async throws -> (Self,Int32) {
        try await Task.detached(priority:.utility) {
            try Task.checkCancellation()
            let (account,server)=try CodexInspectedLogin.connected(home:home,compare:false)
            try Task.checkCancellation()
            return (account.identity,server)
        }.value
    }

    /// Show a live account while a cold CLI signature or a keychain lookup is
    /// pending. This result never stands in for the saved-login comparison.
    package static func connectedPreview(_ target:CodexAccountTransitionTarget) async throws -> Self {
        try await Task.detached(priority:.userInitiated) {
            let (account,server)=try CodexInspectedLogin.connected(home:target.home)
            guard target.witnesses.contains(where:{ witness in
                CodexServerLocation.connectedHome(pid:witness.pid,hints:[target.home],peerPID:server)==target.home &&
                (try? ProcessDiscovery.read(pid:witness.pid))?.contains(where:{
                    $0.agent == .codex && $0.pid==witness.pid && $0.started==witness.started && "/dev/"+$0.tty==witness.tty
                }) == true
            }) else {throw AppError.message("계정 확인 중 세션 연결이 바뀌었습니다.")}
            return account.identity
        }.value
    }
}

public struct CodexSessionAccount: Equatable, Sendable {
    public var sessionID:String
    public var target:CodexAccountTransitionTarget
    public var identity:CodexServerAccountIdentity
    public var sharedSessions:Int
    public var loginGroupName:String?
    public var serverPID:Int32?
    public init(sessionID:String,target:CodexAccountTransitionTarget,identity:CodexServerAccountIdentity,sharedSessions:Int,loginGroupName:String?=nil,serverPID:Int32?=nil) {
        self.sessionID=sessionID;self.target=target;self.identity=identity;self.sharedSessions=sharedSessions
        self.loginGroupName=loginGroupName;self.serverPID=serverPID
    }
    public var individual:Bool {sharedSessions==1}
}

/// A kernel-witnessed TUI-to-app-server connection for one live Codex session.
public struct CodexSessionServerLink:Equatable,Sendable {
    public let sessionID:String
    public let sessionPID:Int32
    public let serverPID:Int32
    public let serverGeneration:String
    public let connectionID:UInt64
    public let logicalBackendID:String
    public let clientCount:Int
    public let serverConnectionCount:Int
    public init(sessionID:String,sessionPID:Int32,serverPID:Int32,serverGeneration:String,connectionID:UInt64,logicalBackendID:String,clientCount:Int,serverConnectionCount:Int) {
        self.sessionID=sessionID;self.sessionPID=sessionPID;self.serverPID=serverPID
        self.serverGeneration=serverGeneration;self.connectionID=connectionID;self.logicalBackendID=logicalBackendID
        self.clientCount=clientCount;self.serverConnectionCount=serverConnectionCount
    }
}
