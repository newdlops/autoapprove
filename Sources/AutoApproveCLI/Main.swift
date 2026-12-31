import Foundation
import AutoApproveCore

@main struct AutoApproveCLI {
    static func printJSON(_ object: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    }
    @MainActor static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var home: URL?
        if let index = arguments.firstIndex(of: "--home"), arguments.indices.contains(index + 1) {
            home = URL(fileURLWithPath: arguments[index + 1]); arguments.removeSubrange(index...index + 1)
        }
        let paths = AppPaths(directory: home)
        let command = arguments.first ?? "help"
        do {
            switch command {
            case "codex-approval-daemon":
                guard arguments.count == 1, home == nil else { throw CancellationError() }
                try await CodexApprovalDaemon.run()
            case ChromeBridge.origin:
                try ChromeBridge.run(paths: paths)
            case "local-name":
                guard arguments.count == 2, ["status","apply"].contains(arguments[1]) else {throw AppError.message("autoapprove local-name status 또는 apply를 사용해주세요.")}
                if arguments[1] == "apply" {try LocalDashboardAddress.applySystem()}
                try printJSON(["ready":LocalDashboardAddress.status() == .ready,"url":LocalDashboardAddress.url().absoluteString,"detail":LocalDashboardAddress.status().detail])
            case "lan-update-install":
                guard arguments.count == 2 else { throw AppError.message("업데이트 작업 파일을 지정해주세요.") }
                try await LANUpdateInstallation.install(jobFile: URL(fileURLWithPath: arguments[1]))
            case "mcp":
                guard arguments.count == 1 || (arguments.count == 3 && arguments[1] == "--profile"),
                      let profile = MCPToolProfile(rawValue: arguments.count == 1 ? "all" : arguments[2]) else {
                    throw AppError.message("autoapprove mcp [--profile all|orchestrator|worker|desktop]")
                }
                await Task.detached { AutoApproveMCPServer.run(paths: paths, profile: profile) }.value
            case "scan":
                let records = try ProcessDiscovery.read()
                var sessions = ProcessDiscovery.sessions(records)
                let directories = ProcessDiscovery.workingDirectories(pids: sessions.map(\.pid))
                for index in sessions.indices { sessions[index].cwd = directories[sessions[index].pid] ?? "" }
                let data = try JSONEncoder().encode(sessions)
                try printJSON(JSONSerialization.jsonObject(with: data))
            case "diagnostics":
                try printJSON(SocketClient.request(path:paths.socket,message:["method":"diagnostics"],timeout:25))
            case "doctor":
                var versions: [String: Any] = [
                    "socket": paths.socket,
                    "appRunning": (try? SocketClient.request(path: paths.socket, message: ["method": "status"])) != nil,
                    "agyHookInstalled": AgyHookInstaller.isInstalled(),
                    "claudeHookInstalled": HookInstaller.isInstalled(),
                    "codexSharedSocketExists": FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/app-server-control/app-server-control.sock").path)
                ]
                if arguments.contains("--codex") {
                    let index=arguments.firstIndex(of:"--codex-home")
                    let home=index.flatMap{arguments.indices.contains($0+1) ? arguments[$0+1]:nil}
                        ?? ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory()+"/.codex"
                    let state=try await CodexManagedServerServices.live.inspect(home,ProcessDiscovery.readSessions())
                    versions["codexManagedServer"]=try JSONSerialization.jsonObject(with:JSONEncoder().encode(state))
                }
                if arguments.contains("--codex-account") {
                    let index=arguments.firstIndex(of:"--codex-home")
                    let home=index.flatMap{arguments.indices.contains($0+1) ? arguments[$0+1]:nil}
                        ?? ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory()+"/.codex"
                    versions["codexAccount"]=try SocketClient.request(path:paths.socket,message:["method":"codexAccountInspection","params":["home":home]],timeout:25)
                }
                try printJSON(versions)
            case "terminal-input":
                guard arguments.count == 2, ["prepare", "install"].contains(arguments[1]) else {
                    throw AppError.message("autoapprove terminal-input prepare 또는 install을 사용해주세요.")
                }
                let executable = URL(fileURLWithPath: CommandLine.arguments[0], relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.resolvingSymlinksInPath()
                let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                if arguments[1] == "prepare" { print(try TerminalInputInstaller.prepare(app: app, ownIdentifier: "local.autoapprove.helper")) }
                else {
                    let result = try await Task.detached { try TerminalInputInstaller.install(app: app, ownIdentifier: "local.autoapprove.helper") }.value
                    print(result.message)
                }
            case "status": try printJSON(SocketClient.request(path: paths.socket, message: ["method": "status"]))
            case "terminal-timings": try printJSON(SocketClient.request(path:paths.socket,message:["method":"terminalTimings"]))
            case "pause", "resume": try printJSON(SocketClient.request(path: paths.socket, message: ["method": "pause", "params": ["paused": command == "pause"]]))
            case "enable", "disable":
                guard arguments.count == 2 else { throw AppError.message("세션 ID를 지정해주세요. autoapprove status로 확인할 수 있습니다.") }
                try printJSON(SocketClient.request(path: paths.socket, message: ["method": "automatic", "params": ["sessionID": arguments[1], "enabled": command == "enable"]], timeout: command == "enable" ? 30 : 3))
            case "restart":
                // --no-resume restarts only; by default the session is then told to go on with its work.
                let ids = arguments.dropFirst().filter { $0 != "--no-resume" }
                guard ids.count == 1 else { throw AppError.message("세션 ID를 지정해주세요. autoapprove status로 확인할 수 있습니다.") }
                try printJSON(SocketClient.request(path: paths.socket, message: ["method": "restart",
                    "params": ["sessionID": ids[0], "resume": !arguments.contains("--no-resume")]]))
            case "serve":
                let engine = try ApprovalEngine(paths: paths, webLoopbackOnly: arguments.contains("--loopback"))
                try engine.start(webByDefault: true)
                if arguments.contains("--web") {
                    var port: UInt16?
                    if let index = arguments.firstIndex(of: "--web-port") {
                        guard index + 1 < arguments.count, let supplied = UInt16(arguments[index + 1]) else { throw AppError.message("웹 포트는 0~65535의 숫자로 지정해주세요.") }
                        port = supplied
                    }
                    try engine.setWebEnabled(true, port: port)
                }
                print("AutoApprove bridge: \(paths.socket)")
                while !Task.isCancelled { try await Task.sleep(nanoseconds: 1_000_000_000) }
                engine.stop()
            case "web":
                var params: JSONObject = [:]
                if arguments.count > 1 {
                    guard ["on", "off"].contains(arguments[1]) else { throw AppError.message("autoapprove web on 또는 off를 사용해주세요.") }
                    params["enabled"] = arguments[1] == "on"
                }
                try printJSON(SocketClient.request(path: paths.socket, message: ["method": "web", "params": params]))
            case "isolate":
                var params: JSONObject = [:]
                if arguments.count > 1 {
                    guard ["on", "off"].contains(arguments[1]) else { throw AppError.message("autoapprove isolate on 또는 off를 사용해주세요.") }
                    params["enabled"] = arguments[1] == "on"
                }
                try printJSON(SocketClient.request(path: paths.socket, message: ["method": "isolation", "params": params]))
            case "desktop-guard":
                var params: JSONObject = [:]
                if arguments.count > 1 {
                    guard ["on", "off"].contains(arguments[1]) else { throw AppError.message("autoapprove desktop-guard on 또는 off를 사용해주세요.") }
                    params["enabled"] = arguments[1] == "on"
                }
                try printJSON(SocketClient.request(path: paths.socket, message: ["method": "desktopGuard", "params": params]))
            case "install-codex-desktop-hook", "remove-codex-desktop-hook":
                guard arguments.count == 1 || (arguments.count == 3 && arguments[1] == "--codex-home") else {
                    throw AppError.message("Codex 홈을 지정하려면 --codex-home PATH를 사용해주세요.")
                }
                let home = arguments.count == 3 ? URL(fileURLWithPath: arguments[2], isDirectory: true) : CodexDesktopHookInstaller.defaultHome
                let installing = command == "install-codex-desktop-hook"
                let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
                let changed = try CodexDesktopHookInstaller.update(home: home, executable: installing ? executable.path : nil,
                                                                   applicationHome: paths.directory.standardizedFileURL.path)
                try printJSON(["changed": changed, "hooks": home.appendingPathComponent("hooks.json").path,
                               "detail": installing ? "Codex의 /hooks에서 AutoApprove 훅을 검토하고 신뢰해주세요." : "AutoApprove의 Codex 포커스 보호 훅이 제거됐습니다."])
            case "codex-desktop-hook":
                let input = FileHandle.standardInput.readDataToEndOfFile()
                guard input.count <= 1_000_000,
                      let payload = (try? JSONSerialization.jsonObject(with: input)) as? JSONObject else { print("{}"); return }
                let response = CodexComputerUseRedirect.response(payload) {
                    let state = try? SocketClient.request(path: paths.socket, message: ["method": "desktopGuard"], timeout: 1)
                    return state?["enabled"] as? Bool ?? true
                }
                try printJSON(response)
            case "install-agy", "remove-agy":
                let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
                try AgyHookInstaller.update(executable: command == "install-agy" ? executable : nil, home: paths.directory.path)
                print("agy 훅 설정을 갱신했습니다. 실행 중인 agy 세션에서 반영되지 않으면 다시 열어주세요.")
            case "hook" where arguments.dropFirst().contains("--agy"):
                var input = Data()
                do {
                    while input.count <= 1_000_000 {
                        guard let chunk = try FileHandle.standardInput.read(upToCount: min(65_536, 1_000_001 - input.count)),
                              !chunk.isEmpty else { break }
                        input.append(chunk)
                    }
                } catch {
                    try printJSON(["decision": "deny", "reason": "AutoApprove 훅 입력을 읽지 못해 안전을 위해 이 도구 호출을 차단했습니다."])
                    return
                }
                if input.count > 1_000_000 {
                    try printJSON(["decision": "deny", "reason": "AutoApprove 훅 입력 크기가 1MB를 초과해 안전을 위해 이 도구 호출을 차단했습니다."])
                    return
                }
                guard let payload = (try? JSONSerialization.jsonObject(with: input)) as? JSONObject else {
                    try printJSON(["decision": "deny", "reason": "AutoApprove 훅 입력 형식을 해석하지 못해 안전을 위해 이 도구 호출을 차단했습니다."])
                    return
                }
                let fields = ["hookEventName","conversationId","fullyIdle","terminationReason","modelName","transcriptPath"]
                var observation = payload.filter { fields.contains($0.key) }
                if let tool = payload["toolCall"] as? JSONObject, let name = tool["name"] as? String {
                    var call: JSONObject = ["name":name]
                    if let id = tool["id"] as? String, !id.isEmpty { call["id"] = id }
                    if let args = tool["args"] as? JSONObject {
                        let keys = ["run_command": "CommandLine", "list_dir": "DirectoryPath", "view_file": "AbsolutePath", "read_file": "AbsolutePath"]
                        if let key = keys[name] {
                            let allowed = name == "read_file" ? [key, "Path"] : [key]
                            call["args"] = args.filter { allowed.contains($0.key) }
                        }
                    }
                    observation["toolCall"] = call
                }
                let isPreToolUse = payload["hookEventName"] as? String == "PreToolUse"
                let timeout = isPreToolUse ? 20 : 7
                let message: JSONObject = ["method":"agyHook","params":observation]
                do {
                    let response = try SocketClient.request(path: paths.socket, message: message, timeout: timeout)
                    try printJSON(response)
                } catch {
                    if isPreToolUse {
                        if let failure = error as? LocalSocketConnectionFailure,
                           failure.code == ENOENT || failure.code == ECONNREFUSED {
                            try printJSON(["decision": "ask"])
                        } else {
                            try printJSON(["decision": "deny", "reason": "AutoApprove 앱과 통신하지 못해 위험 명령 보류 상태를 확인할 수 없어 안전을 위해 이 도구 호출을 차단했습니다."])
                        }
                    } else {
                        try printJSON([:])
                    }
                }
            case "hook":
                do {
                    let input = FileHandle.standardInput.readDataToEndOfFile()
                    guard input.count <= 1_000_000, var payload = try JSONSerialization.jsonObject(with: input) as? JSONObject else { print("{}"); return }
                    let parent = getppid()
                    if let agent = try? ProcessDiscovery.enclosingAgent(of: parent, matching: .claude), getppid() == parent {
                        payload["agentPID"] = agent.pid; payload["agentStarted"] = agent.started
                        payload["tty"] = agent.tty == "??" ? "" : "/dev/" + agent.tty
                    }
                    let response = ClaudeHookClient.run(payload: payload, path: paths.socket)
                    try printJSON(response)
                } catch { print("{}") } // A missing app or timed-out bridge preserves Claude's original permission flow.
            case "install-claude", "remove-claude":
                let executable = URL(fileURLWithPath: CommandLine.arguments[0], relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardized.path
                let backup = try HookInstaller.install(executable: command == "install-claude" ? executable : nil, home: paths.directory.path)
                print(command == "install-claude" ? "Claude 훅을 설치했습니다. 다음 세션 이벤트에서 연결됩니다." : "AutoApprove 훅만 제거했습니다.")
                if let backup { print("기존 설정 백업: \(backup.path)") }
            default:
                print("""
                AutoApprove — local terminal approval manager

                  autoapprove scan          Claude Code·Codex 세션 탐색 (읽기 전용)
                  autoapprove doctor        연결 상태 확인 (--codex / --codex-account)
                  autoapprove diagnostics   진단 상태 조회 (읽기 전용)
                  autoapprove local-name status  이 Mac의 autoapprove 주소 설정 확인
                  autoapprove local-name apply   관리자 권한으로 이 Mac의 로컬 주소 설정
                  autoapprove mcp [--profile all|orchestrator|worker|desktop]   MCP (stdio)
                  autoapprove terminal-input prepare  손쉬운 사용 입력 설정 확인 (읽기 전용 JSON)
                  autoapprove terminal-input install  현재 프로세스의 손쉬운 사용 입력 권한 확인 (서비스 설치 없음)
                  autoapprove status        앱의 세션 및 승인 내역
                  autoapprove terminal-timings  터미널 연결 구간별 시간·병합 횟수 (내용 없는 메모리 통계)
                  autoapprove serve         UI 없이 엔진·웹 관리·Mac 자동 발견 실행
                  autoapprove serve --web   저장된 OFF 설정에도 웹 관리 켜기 (기본 포트 8765)
                  autoapprove serve --loopback  이 Mac의 127.0.0.1에서만 웹 열기·Mac 검색 안 함
                  autoapprove web [on|off]   웹 접속 상태·주소 확인 또는 켜기/끄기
                  autoapprove desktop-guard [on|off]
                                            Claude와 Codex의 포커스 보호 설정 (기본 켬)
                  autoapprove install-agy / remove-agy    Antigravity 터미널 훅 설치·제거
                  autoapprove install-codex-desktop-hook [--codex-home PATH]
                                            Codex 포커스 보호 훅 설치 및 /hooks 신뢰 안내
                  autoapprove remove-codex-desktop-hook [--codex-home PATH]
                                            선택한 Codex 홈에서 AutoApprove 포커스 보호 훅 제거
                  autoapprove enable ID     연결된 세션 자동 승인 켜기
                  autoapprove disable ID    자동 승인 끄기
                  autoapprove restart ID [--no-resume]
                                            세션을 같은 탭에서 같은 대화로 다시 시작하고 진행하던 작업을 이어가도록 입력
                  autoapprove pause         전체 자동 승인 일시정지
                  autoapprove resume        전체 자동 승인 재개
                  autoapprove install-claude Claude 훅 설치 (기존 설정 백업)
                  autoapprove remove-claude  AutoApprove 훅만 제거

                --home PATH로 별도 테스트 데이터 경로를 지정할 수 있습니다.
                """)
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
