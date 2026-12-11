#if DEBUG
import Foundation
@testable import AutoApproveCore

extension ApprovalTests {
    func testExitLaunchPersistenceOmitsSecretsAndPreservesLegacyPlans() throws {
        let process=ProcessDiscovery.parse("42 41 ttys901 42 42 Mon Sep 21 09:00:01 2026 /owned/codex")[0]
        let shell=ProcessDiscovery.parse("41 1 ttys901 41 41 Mon Sep 21 09:00:00 2026 /bin/zsh")[0]
        let session=AgentSession(id:process.key,agent:.codex,pid:42,started:process.started,tty:"/dev/ttys901",cwd:"/owned",terminal:.terminal)
        var plan=SessionExitRecovery(session:session,process:process,shell:shell,conversationID:"00000000-0000-4000-8000-000000000061")
        let legacy=try JSONEncoder().encode(plan)
        try expectNil(JSONDecoder().decode(SessionExitRecovery.self,from:legacy).codexLaunch)
        plan.codexLaunch = .init(executable:"/owned/codex",userHome:"/owned/user",providerHome:"/owned/login",path:"/owned/bin:/usr/bin:/bin")
        let encoded=try JSONEncoder().encode(plan)
        let restored=try JSONDecoder().decode(SessionExitRecovery.self,from:encoded)
        try expectEqual(restored.codexLaunch,plan.codexLaunch)
        try expectEqual(restored.conversationID,plan.conversationID)
        let object=try JSONSerialization.jsonObject(with:encoded) as! JSONObject
        try expectEqual(Set((object["codexLaunch"] as! JSONObject).keys),Set(["executable","userHome","providerHome","path"]))
        for bad in [CodexSessionLaunch(executable:"codex",userHome:"/owned",providerHome:"/owned/login",path:nil),
                    .init(executable:"/owned/codex",userHome:"relative",providerHome:"/owned/login",path:nil),
                    .init(executable:"/owned/codex",userHome:"/owned",providerHome:"/owned/login",path:"/bin\0ignored")] {
            try expectThrows(bad.officialContext(environment:[:]))
        }
    }
    func testAccountRuntimeBindsHomeAndExcludesInheritedAuthentication() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aa-account-runtime-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let binary=root.appendingPathComponent("codex")
        try Data([0xcf,0xfa,0xed,0xfe,0,0,0,0]).write(to:binary)
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:binary.path)
        let target=CodexAccountTransitionTarget(home:root.path,executable:binary.path)
        let runtime=try CodexAccountRuntime(target,verifyExecutable:{_ in},environment:[
            "PATH":"/owned/node/bin:/usr/bin:/bin","HTTPS_PROXY":"http://127.0.0.1:9",
            "CODEX_HOME":"/owned/wrong-home","OPENAI_API_KEY":"owned-decoy",
            "CODEX_ACCESS_TOKEN":"owned-decoy","AUTOAPPROVE_SELECTED_TRANSITION_SOCKET":"/owned/old.sock"])
        try expectEqual(runtime.context.executable,binary.path)
        try expectEqual(runtime.context.environment["CODEX_HOME"],root.resolvingSymlinksInPath().path)
        try expectEqual(runtime.context.environment["PATH"],"/owned/node/bin:/usr/bin:/bin")
        try expectEqual(runtime.context.environment["HTTPS_PROXY"],"http://127.0.0.1:9")
        try expectNil(runtime.context.environment["OPENAI_API_KEY"])
        try expectNil(runtime.context.environment["CODEX_ACCESS_TOKEN"])
        try expectNil(runtime.context.environment["AUTOAPPROVE_SELECTED_TRANSITION_SOCKET"])
        try runtime.validate(target)
        try expectThrows(runtime.validate(.init(home:root.path+"/other",executable:binary.path)))
        try Data([0xcf,0xfa,0xed,0xfe,1]).write(to:binary)
        try expectThrows(runtime.validate(target))
    }
    func testOfficialSelectionRejectsForkAndPreservesChosenHome() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aa-official-choice-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let fork=root.appendingPathComponent("old-codex"),official=root.appendingPathComponent("official-codex")
        for file in [fork,official] {
            try Data([0xcf,0xfa,0xed,0xfe,0,0,0,0]).write(to:file)
            try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:file.path)
        }
        let environment=["PATH":"/usr/bin:/bin","AUTOAPPROVE_NATIVE_RUNTIME_ROOT":"/private/tmp/legacy",
            "AUTOAPPROVE_SELECTED_TRANSITION_SOCKET":"/private/tmp/legacy.sock"]
        let before=try CodexCLIContext.resolve(home:root.path,userHome:root.path,executable:fork.path,environment:environment)!
        let replacement=try CodexCLIContext.resolve(home:root.path,userHome:root.path,executable:official.path,environment:environment)!
        let expected=official.resolvingSymlinksInPath().path
        let verify:@Sendable (String)throws->Void = {path in guard path==expected else {throw AppError.message("Owned rejected fork")} }
        var fallbacks=0
        let selected=try CodexOfficialExecutable.select(preferred:before,verifyExecutable:verify,fallback:{fallbacks+=1;return replacement})!
        try expectEqual(fallbacks,1)
        try expectEqual(selected.executable,expected)
        try expectEqual(selected.environment["CODEX_HOME"],root.resolvingSymlinksInPath().path)
        try expectEqual(selected.environment["HOME"],root.path)
        try expectEqual(selected.environment["PATH"],environment["PATH"])
        try expectNil(selected.environment["AUTOAPPROVE_NATIVE_RUNTIME_ROOT"])
        try expectNil(selected.environment["AUTOAPPROVE_SELECTED_TRANSITION_SOCKET"])
        _ = try CodexOfficialExecutable.select(preferred:replacement,verifyExecutable:verify,fallback:{fallbacks+=1;return before})
        try expectEqual(fallbacks,1,"Existing attested CLI wins without inspecting another runtime")
        try expectThrows(CodexOfficialExecutable.select(preferred:before,verifyExecutable:verify,fallback:{before}))
        try expectThrows(CodexOfficialExecutable.select(preferred:before,verifyExecutable:verify,fallback:{nil}))
        try expectNil(CodexOfficialExecutable.select(preferred:nil,verifyExecutable:verify,fallback:{nil}))
        try Data([0xcf,0xfa,0xed,0xfe,1]).write(to:official)
        try expectThrows(selected.verifyUnchanged())
        try expectThrows(CodexOfficialExecutable.select(preferred:replacement,verifyExecutable:verify,fallback:{nil}))
    }
    func testOfficialNpmResolutionKeepsEnvironmentAndNeverRunsWrapper() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aa-official-npm-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        #if arch(arm64)
        let platform="codex-darwin-arm64",target="aarch64-apple-darwin"
        #else
        let platform="codex-darwin-x64",target="x86_64-apple-darwin"
        #endif
        for layout in ["nested","hoisted","legacy"] {
            let home=root.appendingPathComponent(layout),package=home.appendingPathComponent("node_modules/@openai/codex")
            let wrapper=package.appendingPathComponent("bin/codex.js"),marker=home.appendingPathComponent("wrapper-executed")
            let vendor:URL
            if layout=="nested" {vendor=package.appendingPathComponent("node_modules/@openai/"+platform+"/vendor")}
            else if layout=="hoisted" {vendor=home.appendingPathComponent("node_modules/@openai/"+platform+"/vendor")}
            else {vendor=package.appendingPathComponent("vendor")}
            let binary=vendor.appendingPathComponent(target+"/bin/codex")
            try FileManager.default.createDirectory(at:wrapper.deletingLastPathComponent(),withIntermediateDirectories:true)
            try FileManager.default.createDirectory(at:binary.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(("#!/bin/sh\ntouch "+HookInstaller.quote(marker.path)+"\nexit 1\n").utf8).write(to:wrapper)
            try Data([0xcf,0xfa,0xed,0xfe,0,0,0,0]).write(to:binary)
            for path in [wrapper,binary] {try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:path.path)}
            try JSONSerialization.data(withJSONObject:["name":"@openai/codex","version":"0.169.0","bin":["codex":"bin/codex.js"]]).write(to:package.appendingPathComponent("package.json"))
            let original=try CodexCLIContext.resolve(home:home.path,userHome:home.path,executable:wrapper.path,
                environment:["PATH":"/usr/bin:/bin","AUTOAPPROVE_NATIVE_RUNTIME_ROOT":"/private/tmp/aa-codex-fixture"])!
            let expected=binary.resolvingSymlinksInPath().path
            let selected=try CodexOfficialExecutable.context(original,verifyExecutable:{path in try expectEqual(path,expected)})
            try expectEqual(selected.executable,expected)
            try expectEqual(selected.environment["CODEX_HOME"],home.resolvingSymlinksInPath().path)
            try expectEqual(selected.environment["PATH"],original.environment["PATH"])
            try expectNil(selected.environment["AUTOAPPROVE_NATIVE_RUNTIME_ROOT"])
            try expectFalse(FileManager.default.fileExists(atPath:marker.path))
            try expectThrows(CodexOfficialExecutable.context(original))
            try Data([0xcf,0xfa,0xed,0xfe,1]).write(to:binary)
            try expectThrows(selected.verifyUnchanged())
        }
    }
    func testAccountRuntimeFollowsTheReleaseTheDaemonRuns() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aa-serving-release-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let package=root.appendingPathComponent("packages/app-server-daemon")
        func binary(_ release:String) throws ->URL {
            let file=package.appendingPathComponent("releases/"+release+"/bin/codex")
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data([0xcf,0xfa,0xed,0xfe,0,0,0,0]).write(to:file)
            try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:file.path)
            return file
        }
        let old=try binary("0.177.0"),new=try binary("0.177.1")
        try FileManager.default.createSymbolicLink(at:package.appendingPathComponent("current"),
            withDestinationURL:package.appendingPathComponent("releases/0.177.1"))
        let environment=["PATH":"/owned/bin:/usr/bin:/bin"]
        let session=try CodexCLIContext.resolve(home:root.path,userHome:root.path,executable:old.path,environment:environment)!
        let serving=new.resolvingSymlinksInPath().path,published=package.appendingPathComponent("current/bin/codex").path
        let verify:@Sendable (String)throws->Void={path in guard path==serving else {throw AppError.message("Owned unexpected candidate")}}
        func report(cli:String="0.177.0",server:String="0.177.1",managed:String="0.177.1",path:String?=nil,status:String="running") ->JSONObject {
            ["status":status,"backend":"pid","appServerVersion":server,"cliVersion":cli,"managedCodexVersion":managed,"managedCodexPath":path ?? published]
        }
        var reads=0
        func selection(_ context:CodexCLIContext,_ value:JSONObject?,verify check:@Sendable (String)throws->Void) throws ->CodexCLIContext {
            try CodexAccountRuntime.servingRelease(context,verifyExecutable:check,report:{_ in reads+=1;return value})
        }
        let aligned=try selection(session,report(),verify:verify)
        try expectEqual(aligned.executable,serving,"A window on a replaced release uses the release the daemon runs")
        try expectEqual(aligned.environment["CODEX_HOME"],root.resolvingSymlinksInPath().path)
        try expectEqual(aligned.environment["PATH"],environment["PATH"])
        try aligned.verifyUnchanged()
        try expectEqual(reads,1)
        let unchanged:[JSONObject?]=[report(cli:"0.177.1"),report(managed:"0.177.2"),report(path:old.path),report(status:"stopped"),
            report(cli:"0.164.0",server:"0.165.0",managed:"0.165.0"),nil]
        for value in unchanged {
            try expectEqual(selection(session,value,verify:verify).executable,session.executable,"Only a running daemon's own matching release replaces the command")
        }
        try expectEqual(selection(session,report(),verify:{_ in throw AppError.message("Owned unverified release")}).executable,session.executable,
                        "An unverified release is never selected")
        reads=0
        let current=try CodexCLIContext.resolve(home:root.path,userHome:root.path,executable:published,environment:environment)!
        try expectEqual(selection(current,report(),verify:verify).executable,current.executable)
        let plain=root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at:plain,withIntermediateDirectories:true)
        let other=try CodexCLIContext.resolve(home:plain.path,userHome:root.path,executable:old.path,environment:environment)!
        try expectEqual(selection(other,report(),verify:verify).executable,other.executable)
        let broken=root.appendingPathComponent("broken"),unusable=broken.appendingPathComponent("packages/app-server-daemon/current/bin/codex")
        try FileManager.default.createDirectory(at:unusable.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data([0xcf,0xfa,0xed,0xfe,0,0,0,0]).write(to:unusable)
        try FileManager.default.setAttributes([.posixPermissions:0o644],ofItemAtPath:unusable.path)
        let unreadable=try CodexCLIContext.resolve(home:broken.path,userHome:root.path,executable:old.path,environment:environment)!
        try expectEqual(selection(unreadable,report(),verify:verify).executable,unreadable.executable)
        try expectEqual(reads,0,"The daemon is asked only when the command executable is not its usable release")
        try expectThrows(CodexAccountRuntime.servingRelease(session,verifyExecutable:verify,report:{_ in throw CancellationError()}))
        // Only the account transition asks for this. A caller that sends
        // lifecycle commands through its own context keeps the session's file.
        let target=CodexAccountTransitionTarget(home:root.path,executable:old.path)
        try expectEqual(CodexAccountRuntime(target,verifyExecutable:{_ in},environment:environment).context.executable,old.path)
        let followed=try CodexAccountRuntime(target,verifyExecutable:{_ in},environment:environment,servingRelease:{_ in reads+=1;return report()})
        try expectEqual(followed.context.executable,serving)
        try expectEqual(reads,1)
        try followed.validate(target)
    }
    func testAccountVersionDifferenceNamesTheVersions() throws {
        func output(_ object:JSONObject) throws ->String {String(decoding:try JSONSerialization.data(withJSONObject:object),as:UTF8.self)}
        let command=try CodexAccountTransitionLocal.versionDifference(output(["status":"running","appServerVersion":"0.177.1","cliVersion":"0.177.0","managedCodexVersion":"0.177.1"]))
        try expect(command?.contains("서버(0.177.1)") == true && command?.contains("CLI(0.177.0)") == true)
        let pending=try CodexAccountTransitionLocal.versionDifference(output(["status":"running","appServerVersion":"0.177.0","cliVersion":"0.177.0","managedCodexVersion":"0.177.1"]))
        try expect(pending?.contains("서버(0.177.0)") == true && pending?.contains("관리형 설치(0.177.1)") == true)
        let others:[JSONObject]=[
            ["status":"running","appServerVersion":"0.177.1","cliVersion":"0.177.1","managedCodexVersion":"0.177.1"],
            ["status":"stopped","appServerVersion":"0.177.1","cliVersion":"0.177.0","managedCodexVersion":"0.177.1"],
            ["status":"running","appServerVersion":"0.165.0","cliVersion":"0.164.0","managedCodexVersion":"0.165.0"],
            ["status":"running","appServerVersion":"0.177.1","cliVersion":"0.177.0\u{1B}[31m","managedCodexVersion":"0.177.1"],
            ["status":"running","appServerVersion":"0.177.1","managedCodexVersion":"0.177.1"]]
        for other in others {try expectNil(CodexAccountTransitionLocal.versionDifference(output(other)))}
        try expectNil(CodexAccountTransitionLocal.versionDifference("not json"))
    }
}
#endif
