import AutoApproveCore

enum AppHelp {
    static let guide = "앱 버전, 시작 방법, 자동 응답 규칙과 문제 해결 안내를 엽니다. ⌘/"
    static let connections = "질문·작업 완료 알림 권한, 덮개를 닫아도 계속 작업, Terminal 연결, Claude 훅, VS Code 확장의 연결 상태를 확인합니다."
    static let history = "종료된 세션을 포함한 전체 승인 내역을 검색하고 요청 내용과 전달 결과를 확인합니다."
    static let search = "프로젝트 이름·전체 경로, 표시 이름·메모·원래 터미널 제목, Git 브랜치·커밋, Claude Code·Codex, TTY 또는 PID로 실행 중인 세션을 찾습니다."
    static let tty = "터미널 탭의 식별자입니다. 같은 프로젝트를 여러 창에서 실행할 때 구분할 수 있습니다."
    static let pid = "실행 중인 Claude Code·Codex 프로세스의 번호입니다."
    static let automaticDescription = "일반 권한 요청과 예·아니오 확인에는 이번 요청만 허용합니다. 지원 확인 질문에는 0.5초 후 응답합니다. 시스템 경로와 디스크·볼륨 전체 삭제는 차단합니다. 대상이 불분명한 삭제는 직접 확인합니다. 보안·접근 권한, 시스템 설정, 관리자 권한 요청은 원래 승인창에서 직접 결정할 수 있습니다. 오류 재시도는 원본 세션에서 이어갑니다."
    static let sendingAnswer = "답변을 보내고 있습니다. 중복 전송을 막기 위해 완료될 때까지 기다려주세요."
    static let quit = "AutoApprove와 자동 승인을 종료합니다. Claude Code·Codex 터미널은 계속 실행됩니다."

    static func gitBranch(_ session: AgentSession) -> String {
        guard !session.cwd.isEmpty else { return "세션의 현재 폴더를 확인한 뒤 Git 브랜치를 표시합니다." }
        guard let state = session.gitBranch else { return "현재 폴더의 Git 브랜치를 확인하고 있습니다.\n\(session.cwd)" }
        switch state.kind {
        case .branch: return "현재 폴더의 Git 브랜치: \(state.name ?? "")\n\(session.cwd)\n브랜치를 바꾸면 자동으로 갱신합니다."
        case .detached: return "브랜치에 연결되지 않은 커밋을 보고 있습니다.\n커밋: \(state.name ?? "")\n\(session.cwd)"
        case .notRepository: return "이 폴더와 상위 폴더에 Git 저장소가 없습니다.\n\(session.cwd)"
        case .unavailable: return "현재 폴더의 Git 브랜치를 확인하지 못했습니다. 자동으로 다시 확인합니다.\n\(state.detail ?? session.cwd)"
        }
    }

    static func pause(_ paused: Bool) -> String {
        paused ? "자동 승인을 재개합니다. 처리 가능한 Codex 질문은 다시 0.5초를 기다린 뒤 자동 응답합니다."
            : "모든 세션의 새 자동 승인을 멈춥니다. 이미 시작된 터미널 작업은 계속됩니다."
    }

    static func approvalSource(_ session: AgentSession) -> String {
        if session.canReconnectCodexApprovals {
            return session.automatic ? "이전 대화와 연결돼 있습니다. 대화 연결 확인에서 현재 대화를 선택하세요."
                : "자동 승인을 켜면 이 탭의 현재 대화를 다시 확인하고 연결합니다."
        }
        if session.codexApprovalConflict == true {
            return "현재 대화 ID를 확인하는 동안 승인 입력을 보류합니다. 고정한 부모 대화가 있으면 연결할 대화를 확인하세요."
        }
        if session.codexApprovalMonitoring == true {
            return "Codex 서버에서 이 대화의 승인 요청을 감시합니다. 상태 창을 열거나 탭을 선택할 필요가 없습니다."
        }
        return channel(session.channel)
    }

    static func automatic(_ session: AgentSession, paused: Bool) -> String {
        if session.codexApprovalConflict == true { return approvalSource(session) }
        if session.phase == .ended { return "종료된 세션입니다. 실행 중인 세션에서 자동 승인을 설정하세요." }
        if !session.canApprove {
            return session.automatic ? "연결이 끊겨 자동 승인이 대기 중입니다. 끄면 연결 복원 후에도 자동 승인하지 않습니다."
                : "연결 설정에서 Terminal, Claude 훅 또는 VS Code 확장을 먼저 연결하세요."
        }
        if !session.backgroundChildren.isEmpty {
            return (paused ? "전체 일시정지 중입니다. 재개 후 적용됩니다.\n" : "")
                + "메인과 백그라운드 \(session.backgroundChildren.count)개의 자동 승인을 함께 \(session.automatic ? "끕니다" : "켭니다"). 예·아니오·허용 확인에는 이번 요청만 허용합니다."
        }
        if paused { return "전체 일시정지 중입니다. 이 스위치로 세션 설정을 정하고 전체 재개 후 적용합니다." }
        return session.automatic ? "이 세션의 자동 승인을 끕니다. 이후 권한 요청은 터미널에서 직접 확인합니다."
            : automaticDescription
    }

    static func phase(_ session: AgentSession) -> String {
        if session.codexApprovalConflict == true { return approvalSource(session) }
        if session.automaticWaitingForConnection { return "자동 승인 설정은 켜져 있지만 요청을 받을 연결이 없습니다. 연결 설정을 확인하세요." }
        if session.isMonitoring { return "다음 지시를 받을 수 있지만 백그라운드 작업 또는 예약된 후속 작업이 남아 있습니다. 대기 중 개수에 포함하며 모든 작업이 끝났다는 뜻은 아닙니다." }
        switch session.phase {
        case .working: return "Claude Code·Codex가 작업을 진행 중인 것으로 감지했습니다."
        case .idle: return "다음 지시를 기다리는 입력 대기 상태로 감지했습니다. 출력이 조용하다는 이유만으로 대기로 판단하지 않습니다."
        case .approval: return "실행·파일 변경 등의 권한 요청을 기다리고 있습니다. 자동 승인 설정과 연결을 확인하세요."
        case .input: return "응답이 필요한 질문입니다. 지원하는 Claude 질문은 현재 요청에서 직접 허용할 수 있으며 자동 승인 설정도 따릅니다. 다른 질문은 터미널에서 답해주세요."
        case .unknown: return "현재 작업 상태를 판별할 근거가 부족합니다. 작업이 멈췄거나 끝났다는 뜻은 아닙니다."
        case .ended: return "도구 실행이 종료되었습니다. 저장된 승인 내역은 계속 확인할 수 있습니다."
        }
    }

    static func reveal(_ session: AgentSession, opening: Bool) -> String {
        if opening { return "선택한 터미널을 열고 있습니다. 잠시 기다려주세요." }
        if session.terminal == .claudeBackground, session.phase != .ended {
            return "Claude의 백그라운드 가상 터미널입니다. 독립된 Terminal 탭이 아니므로 원래 Claude 세션에서 확인해주세요."
        }
        guard session.canReveal else {
            if session.phase == .ended { return "종료된 세션의 터미널로 이동할 수 없습니다." }
            if session.terminal == .unknown, let host = session.hostName { return "\(host)의 탭 이동은 지원하지 않습니다. 해당 앱에서 직접 확인해주세요." }
            return "이 세션의 터미널 연결을 먼저 설정하세요. VS Code는 확장이 필요합니다."
        }
        switch session.terminal {
        case .terminal, .iterm: return "이 세션의 탭을 앞으로 가져오고 창에 3초 동안 파란 테두리와 프로젝트명을 표시합니다."
        case .orca: return "Orca에서 이 세션의 터미널 탭으로 전환하고 Orca를 앞으로 가져옵니다."
        default: return "VS Code에서 이 세션의 터미널을 선택하고 이름이 포함된 알림을 표시합니다."
        }
    }

    static func channel(_ channel: ApprovalChannel) -> String {
        switch channel {
        case .none: return "세션은 발견했지만 승인 요청을 받는 연결이 없습니다."
        case .hook: return "Claude가 보내는 권한 요청과 작업 이벤트를 직접 받습니다. 일부 요청은 터미널 연결로 확인합니다."
        case .terminalScreen: return "macOS Terminal 화면에서 지원하는 승인 요청을 감지하고 해당 탭에 응답합니다."
        case .vscodeScreen: return "AutoApprove Bridge가 전달한 VS Code 터미널 출력에서 승인 요청을 감지합니다."
        case .itermScreen: return "iTerm2 화면에서 지원하는 승인 요청을 감지하고 해당 세션에 응답합니다."
        case .orcaScreen: return "Orca 명령줄 도구로 해당 터미널의 현재 화면을 읽고, 지원하는 승인 요청에 응답합니다."
        case .tmuxScreen: return "Mac과 휴대폰이 같은 tmux 창의 화면·커서·입력을 공유합니다. tmux는 각 Mac에만 설치하며 휴대폰은 브라우저를 사용합니다."
        case .ptyScreen: return "AutoApprove가 만든 PTY의 현재 화면을 확인하고 같은 PTY에 승인 입력을 전달합니다. 웹에서 직접 입력할 수 있습니다."
        }
    }

    static func result(_ result: AuditResult) -> String {
        switch result {
        case .delivered: return "승인 또는 질문 응답을 전달한 기록입니다. 명령 실행이 성공했다는 뜻은 아닙니다."
        case .review: return "승인 전달에 실패했거나 결과를 확인하지 못했습니다. 상세 내역의 사유를 확인하세요."
        case .manual: return "자동으로 답하지 않고 원래 터미널에서 직접 확인하도록 넘긴 요청입니다."
        case .queued: return "답변을 저장하고 연결된 도구에 전달할 차례를 기다리고 있습니다. 아직 응답 전달이나 작업 완료를 확인한 상태는 아닙니다."
        }
    }
}
