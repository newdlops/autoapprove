import Foundation

/// One account operation keeps the same attested executable and selected home
/// through observation, restart and verification. A later operation resolves
/// again, so an installed CLI update is never hidden by a process-wide cache.
struct CodexAccountRuntime:Sendable {
    let context:CodexCLIContext
    let verifyExecutable:@Sendable (String)throws->Void
    private let official:Bool

    init(_ target:CodexAccountTransitionTarget,
         verifyExecutable:(@Sendable (String)throws->Void)?=nil,
         inspectionOnly:Bool=false,
         environment:[String:String]=ProcessInfo.processInfo.environment,
         servingRelease report:((CodexCLIContext)throws->JSONObject?)?=nil) throws {
        // A selected-home account operation must not acquire the app process's
        // API key/token instead. Keep executable lookup and ordinary transport
        // settings; authentication belongs to the selected Codex home.
        let inherited:Set<String>=["PATH","ZDOTDIR","LANG","LC_ALL","LC_CTYPE",
            "HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","NO_PROXY",
            "http_proxy","https_proxy","all_proxy","no_proxy","SSL_CERT_FILE","SSL_CERT_DIR"]
        var env=environment.filter{inherited.contains($0.key)}
        env["PATH"]=env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let records=target.witnesses.prefix(50).flatMap {witness in
            ((try? ProcessDiscovery.read(pid:witness.pid)) ?? []).filter {
                $0.pid==witness.pid && $0.started==witness.started && "/dev/"+$0.tty==witness.tty
            }
        }
        var executable=target.executable=="codex" ? nil:target.executable
        if inspectionOnly,verifyExecutable==nil,executable==nil,records.isEmpty {
            executable=try? CodexManagedPackageSelection.selectedExecutable(home:target.home)
        }
        let verify:@Sendable (String)throws->Void
        if let verifyExecutable { verify=verifyExecutable }
        else if inspectionOnly { verify={try CodexOfficialExecutable.verifyForInspection($0)} }
        else if let signatures = target.signatures { verify = signatures.verify }
        else { verify=CodexOfficialExecutable.operationVerifier() }
        let selected:CodexCLIContext?
        // Only internal transport fixtures provide a verifier. Public services
        // always resolve the original signed native CLI, including npm installs.
        if let verifyExecutable {
            selected=try CodexCLIContext.resolve(home:target.home,userHome:NSHomeDirectory(),executable:executable,records:records,environment:env)
            if let selected {try verifyExecutable(selected.executable)}
        } else {
            selected=try CodexOfficialExecutable.resolve(home:target.home,userHome:NSHomeDirectory(),executable:executable,records:records,environment:env,verifyExecutable:verify)
        }
        guard let selected else {throw AppError.message("공식 Codex CLI를 찾지 못했습니다. Codex 설치를 확인해주세요.")}
        context=try report.map{try Self.servingRelease(selected,verifyExecutable:verify,report:$0)} ?? selected
        official=verifyExecutable==nil
        self.verifyExecutable=verify
        try validate(target)
    }

    /// Every step of one account transition selects its command executable
    /// this way. Other callers keep the session's own executable, because
    /// they send lifecycle commands through a context of their own.
    static func forTransition(_ target:CodexAccountTransitionTarget,
                              verifyExecutable:(@Sendable (String)throws->Void)?,inspectionOnly:Bool=false) throws ->Self {
        try .init(target,verifyExecutable:verifyExecutable,inspectionOnly:inspectionOnly,servingRelease:daemonReport)
    }

    /// The daemon's updater can install a newer managed release and restart
    /// the server while every open window keeps the executable that started
    /// it. Account commands then belong to the release the daemon reports as
    /// its own. Every other difference, and any doubt about that release,
    /// keeps the original selection. The result still has to pass the
    /// caller's version barrier, and no candidate runs before it is verified.
    static func servingRelease(_ selected:CodexCLIContext,verifyExecutable:@Sendable (String)throws->Void,
                               report:(CodexCLIContext)throws->JSONObject?) throws ->CodexCLIContext {
        try Task.checkCancellation()
        guard let home=selected.environment["CODEX_HOME"],
              let package=try? CodexManagedPackageSelection.selectedExecutable(home:home) else{return selected}
        let managed=URL(fileURLWithPath:package).resolvingSymlinksInPath().path
        guard managed != URL(fileURLWithPath:selected.executable).resolvingSymlinksInPath().path,
              let version=try report(selected),version["status"] as? String=="running",
              let server=version["appServerVersion"] as? String,CodexAccountTransitionLocal.supported(server),
              let cli=version["cliVersion"] as? String,cli != server,
              version["managedCodexVersion"] as? String==server,
              let published=version["managedCodexPath"] as? String,published.hasPrefix("/"),
              URL(fileURLWithPath:published).resolvingSymlinksInPath().path==managed,
              let replacement=try? selected.selectingNativeExecutable(managed),
              (try? verifyExecutable(replacement.executable)) != nil,
              (try? replacement.verifyUnchanged()) != nil else{return selected}
        return replacement
    }
    static func daemonReport(_ context:CodexCLIContext) throws ->JSONObject? {
        let result:CommandResult
        do {result=try context.run(["app-server","daemon","version"])}
        catch is CancellationError {throw CancellationError()}
        catch {return nil}
        guard result.status==0,let data=result.output.data(using:.utf8) else{return nil}
        return (try? JSONSerialization.jsonObject(with:data)) as? JSONObject
    }

    func validate(_ target:CodexAccountTransitionTarget) throws {
        try Task.checkCancellation()
        guard context.environment["CODEX_HOME"] == (try CodexAccountTransitionTarget.canonicalHome(target.home)) else {
            throw AppError.message("조회할 Codex 로그인 홈이 바뀌었습니다. 다시 확인해주세요.")
        }
        try context.verifyUnchanged()
    }
    func connectedServerIdentity(home:String) throws ->[String] {
        guard official else { return [] }
        return try connectedServerIdentity(CodexQueueConnection(home: home))
    }
    func connectedServerIdentity(_ connection: CodexQueueConnection) throws -> [String] {
        guard official else { return [] }
        let peer = try CodexOfficialExecutable.verifyServer(connection)
        return [String(peer.pid),String(peer.auditPidVersion)]
    }
}
