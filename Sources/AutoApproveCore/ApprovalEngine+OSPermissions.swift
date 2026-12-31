import Foundation
import Combine
import CoreGraphics
import TerminalInputSupport

extension ApprovalEngine {

    func osPermissionSource(_ session:AgentSession)->String {"\(session.agent.rawValue):\(session.pid):\(session.started):\(session.tty)"}
    private func saveOSPermissionPolicy(_ session:AgentSession,_ policy:OSPermissionPolicy) throws {
        var policy=policy;policy.revision=UUID().uuidString
        let value=OSPermissionPolicyEnvelope(source:osPermissionSource(session),policy:policy)
        try store.set("osPermissionPolicy:"+session.id,String(decoding:JSONEncoder().encode(value),as:UTF8.self))
        sessions[session.id]?.osPermissionPolicy=policy
        osPermissionPolicySources[session.id]=osPermissionSource(session)
    }
    public func applyGroupOSPermissions(_ expected: SessionGroup, kinds: Set<OSPermissionKind>, allow: Bool) async throws -> [GroupOSPermissionResult] {
        guard !kinds.isEmpty, kinds.isSubset(of: Set(OSPermissionKind.automaticCases)) else {
            throw AppError.message("일괄 변경할 권한을 선택해주세요.")
        }
        let editID = UUID(), olderEdits = Array(groupPolicyEdits.keys), epoch = observationEpoch
        let cached = groupConnectionObservation?.sessions ?? []
        let targets = Set(expected.members.compactMap(\.runtimeID) + expected.members.compactMap { SessionGroupMatching.match($0, in: cached)?.id })
        groupPolicyEdits[editID] = GroupPolicyEdit(sessions: targets, agents: Set(expected.members.map(\.agent)), kinds: kinds)
        defer {
            groupPolicyEdits.removeValue(forKey: editID)
            for id in targets where !settingSessionPolicy(id) {
                if let host = sessions[id].flatMap({ ScreenHost(kind: $0.terminal) }) { requestScreenRefresh(host, ids: [id]) }
            }
        }
        if let discoveryTask { await discoveryTask.value }
        // Each edit needs its own ownership check. Joining an older edit's
        // blocked read can also reverse which policy is applied last.
        var observed = try await readSessionGroupSessions(reconcile: false, priority: .userInitiated, shareMetadata: false)
        let unresolved = expected.members.filter { SessionGroupMatching.policySession($0, in: observed) == nil }
        if !unresolved.isEmpty {
            let needsDiscovery = unresolved.contains { member in
                guard let runtime = member.runtimeID else { return member.tabShell != nil }
                return !observed.contains { $0.id == runtime }
            }
            let missingIdentity = unresolved.contains { member in
                observed.contains { $0.id == member.runtimeID && $0.conversationID == nil && !$0.providerIdentityAmbiguous }
            }
            if needsDiscovery { await refreshDiscovery() }
            if needsDiscovery || missingIdentity {
                try Task.checkCancellation()
                guard observationEpoch == epoch, !remoteInputStopped else { throw CancellationError() }
                observed = try await readSessionGroupSessions(reconcile: false, priority: .userInitiated, shareMetadata: false)
            }
        }
        try Task.checkCancellation()
        guard observationEpoch == epoch, !remoteInputStopped else { throw CancellationError() }
        let groups = try SessionGroupStore(directory: paths.directory).load()
        guard !groupClearActive(expected.id), let group = groups.first(where: { $0.id == expected.id }),
              group.sameMembership(as: expected) else {
            throw AppError.message("그룹 구성이 바뀌었거나 초기화 중입니다. 그룹을 새로고침한 뒤 다시 열어주세요.")
        }
        let matches = group.members.map { SessionGroupMatching.policySession($0, in: observed) }
        let owners = Dictionary(grouping: matches.compactMap { $0 }, by: \.id)
        var results: [GroupOSPermissionResult] = []
        withScreenPublicationBatch {
            for (member, match) in zip(group.members, matches) {
                func record(_ outcome: GroupOSPermissionResult.Outcome, _ detail: String) {
                    results.append(.init(id: member.id, member: member.diagnosticLabel, outcome: outcome, detail: detail))
                }
                guard let match else {
                    let active = observed.filter { SessionGroupMatching.ownsTerminal(member, $0) }
                    if active.isEmpty { record(.skipped, "원래 프로세스나 터미널 탭을 현재 실행 목록에서 확인할 수 없습니다.") }
                    else { record(.skipped, "저장된 대화와 실행 중인 탭의 신원 증거가 부족하거나 서로 충돌합니다.") }
                    continue
                }
                guard owners[match.id]?.count == 1, !group.members.contains(where: {
                    $0.id != member.id && SessionGroupMatching.ownsTerminal($0, match)
                }) else { record(.skipped, "여러 구성원이 같은 실행 세션에 연결되어 있습니다."); continue }
                guard let session = sessions[match.id], session.phase != .ended,
                      osPermissionSource(session) == osPermissionSource(match.session) else {
                    record(.skipped, "확인 중에 구성원 프로세스나 터미널이 바뀌었습니다.")
                    continue
                }
                let existing = Set(osPermissionPolicySources[session.id] == osPermissionSource(session) ? session.osPermissionPolicy?.allowed ?? [] : [])
                let applicable = kinds.subtracting(groupPolicyEdits[editID]?.superseded[session.id] ?? [])
                guard !applicable.isEmpty else { record(.skipped, "더 최근에 요청한 설정이 적용됐습니다."); continue }
                let updated = allow ? existing.union(applicable) : existing.subtracting(applicable)
                do {
                    if updated != existing { try persistOSPermissionPolicy(session.id, allowed: Array(updated)) }
                    supersedeGroupPolicyEdits(olderEdits, sessionID: session.id, kinds: applicable)
                    if updated == existing { record(.alreadySet, "이미 설정됨") }
                    else { record(.changed, allow ? "허용 적용" : "허용 해제") }
                } catch {
                    record(.skipped, error.localizedDescription)
                }
            }
        }
        return results
    }

    private func supersedeGroupPolicyEdits(_ edits: [UUID], sessionID: String, kinds: Set<OSPermissionKind>) {
        for edit in edits {
            guard let overlap = groupPolicyEdits[edit]?.kinds.intersection(kinds), !overlap.isEmpty else { continue }
            groupPolicyEdits[edit]?.superseded[sessionID, default: []].formUnion(overlap)
        }
    }

    public func setOSPermissionPolicy(_ id:String,allowed:[OSPermissionKind]) throws {
        try persistOSPermissionPolicy(id, allowed: allowed)
        supersedeGroupPolicyEdits(Array(groupPolicyEdits.keys), sessionID: id, kinds: Set(OSPermissionKind.automaticCases))
    }

    private func persistOSPermissionPolicy(_ id:String,allowed:[OSPermissionKind]) throws {
        guard !allowed.contains(.authentication) else {throw RemoteHTTPError(400,"Mac 사용자 인증은 자동 승인 정책으로 허용할 수 없습니다.")}
        guard let session=sessions[id],session.agent != .shell,session.pid>0,session.phase != .ended else {throw RemoteHTTPError(404,"실행 중인 Codex·Claude 세션을 선택해주세요.")}
        var policy=osPermissionPolicySources[id]==osPermissionSource(session) ? session.osPermissionPolicy ?? .init():.init();policy.allowed=Array(Set(allowed)).sorted {$0.rawValue<$1.rawValue}
        let event=AuditEvent(sessionID:id,summary:"OS 권한 정책 변경",outcome:allowed.isEmpty ? "직접 확인":"허용: "+policy.allowed.map(\.title).joined(separator:", "),source:"세션 OS 권한 정책",context:AuditContext(session:session))
        guard log(event) else {throw RemoteHTTPError(503,"정책 변경 기록을 저장하지 못했습니다.")}
        try saveOSPermissionPolicy(session,policy)
        osPermissionTransitions=osPermissionTransitions.filter {$0.value.sessionID != id || allowed.contains($0.value.kind)}
        for (key,claim) in osPermissionClaims where claim.sessionID==id && osPermissionRequests[key].map({!allowed.contains($0.kind)})==true {osPermissionClaims.removeValue(forKey:key)}
        cancelCodexProgressCheck(id);codexProgressTrackers.removeValue(forKey:id)
        publish()
    }
    private func verifiedOSPermissionLaunch(_ request:OSPermissionRequest,session:AgentSession)->Bool {
        guard let target=request.requester,let observed=osPermissionLaunches[request.immutableToken],
              observed.matches(session) else {return false}
        let current=OSPermissionLaunch(target,services:osPermissionServices)
        return observed.stillEnclosesSameAgent(as:current) && current.matches(session)
    }
    public func assignOSPermission(_ id:String,requestID:String,token:String,remember:Bool) throws {
        guard let session=sessions[id],session.agent != .shell,session.phase != .ended,
              let request=osPermissionRequests[requestID],request.isPending,request.phase == .waiting,
              request.immutableToken==token,let target=request.requester,let seen=osPermissionSeen[requestID],Date().timeIntervalSince(seen)<6 else {throw RemoteHTTPError(409,"현재 OS 요청과 앱 신원을 다시 확인해주세요.")}
        guard !request.isManagementApp else {throw RemoteHTTPError(409,"AutoApprove 자체의 권한은 CLI 세션 정책에 연결할 수 없습니다. Mac에서 직접 설정해주세요.")}
        guard request.sessionID==nil || request.sessionID==id else {throw RemoteHTTPError(409,"다른 세션에 연결된 요청입니다.")}
        guard verifiedOSPermissionLaunch(request,session:session) else {throw RemoteHTTPError(409,"요청 앱의 실행 경로가 바뀌었습니다. Mac에서 현재 요청을 확인해주세요.")}
        if remember {
            guard !target.isSharedController else {throw RemoteHTTPError(409,"여러 세션이 공유하는 제어 앱은 현재 요청만 연결할 수 있습니다.")}
            if case .detached = osPermissionLaunches[token],sessions.values.contains(where:{$0.id != id && $0.phase != .ended && $0.osPermissionPolicy?.targets.contains(where:{$0.matches(target)})==true}) {throw RemoteHTTPError(409,"이 앱은 다른 실행 세션에 등록되어 있습니다. 그 세션에서 먼저 해제해주세요.")}
        }
        guard log(AuditEvent(sessionID:id,summary:"OS 권한 요청 연결 · "+target.name,outcome:remember ? "이 세션의 테스트 앱 등록":"현재 요청만 연결",source:"세션 OS 권한 정책",context:AuditContext(session:session),request:request.content)) else {throw RemoteHTTPError(503,"요청 연결 기록을 저장하지 못했습니다.")}
        if remember {
            var policy=osPermissionPolicySources[id]==osPermissionSource(session) ? session.osPermissionPolicy ?? .init():.init();policy.targets.removeAll {$0.id==target.id};policy.targets.append(target)
            guard policy.targets.count<=32 else {throw RemoteHTTPError(400,"세션당 등록 앱은 32개까지입니다.")}
            try saveOSPermissionPolicy(session,policy)
        }
        osPermissionClaims[requestID]=(id,token,osPermissionSource(session));osPermissionRequests[requestID]?.sessionID=id
        osPermissionRequests[requestID]?.needsAppConfirmation=nil
        publishOSPermissions();publish()
    }
    public func removeOSPermissionTarget(_ id:String,targetID:String) throws {
        guard let session=sessions[id] else {throw RemoteHTTPError(404,"세션을 찾지 못했습니다.")}
        var policy=session.osPermissionPolicy ?? .init();policy.targets.removeAll {$0.id==targetID}
        guard log(AuditEvent(sessionID:id,summary:"OS 권한 등록 앱 해제",outcome:"후속 자동 승인 중지",source:"세션 OS 권한 정책",context:AuditContext(session:session))) else {throw RemoteHTTPError(503,"정책 변경 기록을 저장하지 못했습니다.")}
        try saveOSPermissionPolicy(session,policy)
        osPermissionTransitions=osPermissionTransitions.filter {!($0.value.sessionID==id && $0.value.target.id==targetID)}
        for (key,claim) in osPermissionClaims where claim.sessionID==id && osPermissionRequests[key]?.requester?.id==targetID {osPermissionClaims.removeValue(forKey:key)}
        publish()
    }
    public func acknowledgeOSPermission(_ id:String,requestID:String,token:String) throws {
        guard var request=osPermissionRequests[requestID],request.sessionID==id,request.immutableToken==token,let session=sessions[id] else {throw RemoteHTTPError(409,"이 세션에 연결된 원래 요청을 확인해주세요.")}
        guard log(AuditEvent(sessionID:id,summary:"OS 권한 결과 직접 확인",outcome:"사용자가 확인 완료로 표시",source:"세션 OS 권한 정책",context:AuditContext(session:session),request:request.content)) else {throw RemoteHTTPError(503,"확인 기록을 저장하지 못했습니다.")}
        request.phase = .resolved;request.detail="사용자가 Mac에서 처리 완료로 표시했습니다. OS 권한 부여 여부는 원래 앱에서 확인해주세요."
        try store.set("osPermissionReceipt:"+requestID,String(decoding:JSONEncoder().encode(request),as:UTF8.self))
        osPermissionReceipts.insert(requestID);osPermissionRequests[requestID]=request;publishOSPermissions();publish()
    }
    /// Explicit per-request response. Automatic policy and session AUTO are not changed.
    public func respondOSPermission(_ id:String,requestID:String,token:String,buttonID:String) throws {
        guard !remoteInputStopped,!snapshot.paused,osPermissionActing==nil,
              let original=sessions[id],original.agent != .shell,original.phase != .ended,
              let request=osPermissionRequests[requestID],request.sessionID==id,request.phase == .waiting,
              request.immutableToken==token,!request.isManagementApp,request.requester != nil,
              request.action != .manual,request.action != .enableSetting,
              let choice=request.buttons?.first(where:{$0.id==buttonID}),
              let seen=osPermissionSeen[requestID],Date().timeIntervalSince(seen)<6,
              !osPermissionReceipts.contains(requestID),!automaticInputBusy(id) else {throw RemoteHTTPError(409,"이 세션에 연결된 현재 OS 요청과 버튼을 다시 확인해주세요. 전체 일시정지 중에는 응답할 수 없습니다.",diagnostics:["delivery":"not_started"])}
        let source=osPermissionSource(original),epoch=osPermissionEpoch
        func authorized()->Bool {
            guard epoch==osPermissionEpoch,!remoteInputStopped,!snapshot.paused,
                  let current=sessions[id],current.phase != .ended,osPermissionSource(current)==source,
                  let currentRequest=osPermissionRequests[requestID],currentRequest.immutableToken==token,currentRequest.sessionID==id,currentRequest.buttons?.contains(choice)==true,
                  let records=try? singleProcessReader(original.pid) else {return false}
            return verifiedOSPermissionLaunch(request,session:current) && records.contains {$0.pid==original.pid && $0.started==original.started && "/dev/"+$0.tty==original.tty && $0.agent==original.agent}
        }
        guard authorized() else {throw RemoteHTTPError(409,"원래 세션 프로세스가 바뀌어 OS 버튼을 누르지 않았습니다.",diagnostics:["delivery":"not_started"])}
        osPermissionActing=requestID;defer {osPermissionActing=nil}
        var event=AuditEvent(sessionID:id,summary:"OS 요청 직접 응답 · "+choice.title,outcome:"버튼 전달 전 확인",source:"세션 OS 요청 응답",context:AuditContext(session:original),request:request.content)
        guard log(event) else {throw RemoteHTTPError(503,"OS 응답 기록을 저장하지 못했습니다.",diagnostics:["delivery":"not_started"])}
        var receipt=request;receipt.phase = .uncertain;receipt.detail="OS 버튼 전달 시작 기록이 있습니다. 결과 미확인 시 다시 누르지 않습니다."
        try store.set("osPermissionReceipt:"+requestID,String(decoding:JSONEncoder().encode(receipt),as:UTF8.self))
        osPermissionReceipts.insert(requestID);osPermissionRequests[requestID]?.phase = .approving
        let delivery=osPermissionServices.respond(request,choice,authorized)
        switch delivery {
        case .sent:
            receipt.phase=choice.kind == .openSettings ? .settings:.submitted
            receipt.detail="‘\(choice.title)’ 버튼을 원래 Mac 창에 한 번 전달했습니다. 원래 앱에서 결과를 확인해주세요."
            if choice.kind == .openSettings,let target=request.requester {osPermissionTransitions[requestID] = .init(target:target,kind:request.kind,sessionID:id,source:source,until:Date().addingTimeInterval(30))}
            event.outcome="선택한 OS 버튼 전달 · "+choice.title
        case .unavailable(let message):receipt.detail=message;event.outcome="OS 버튼 미전달 · 확인 필요"
        case .uncertain(let message):receipt.detail=message;event.outcome="OS 버튼 결과 미확인"
        }
        osPermissionRequests[requestID]=receipt
        try store.set("osPermissionReceipt:"+requestID,String(decoding:JSONEncoder().encode(receipt),as:UTF8.self));_ = log(event)
        publishOSPermissions();publish()
        switch delivery {
        case .sent:break
        case .unavailable(let message):throw RemoteHTTPError(409,message,diagnostics:["delivery":"not_started"])
        case .uncertain(let message):throw RemoteHTTPError(409,message,diagnostics:["delivery":"unknown"])
        }
    }
    func hasOSPermissionWait(_ id:String)->Bool {
        osPermissionRequests.values.contains {!$0.isManagementApp && $0.isPending && ($0.sessionID==nil || $0.sessionID==id)}
    }
    private func publishOSPermissions() {
        var status=snapshot.osPermissions ?? .init()
        status.requests=osPermissionRequests.values.sorted {a,b in a.observedAt==b.observedAt ? a.id<b.id:a.observedAt>b.observedAt}
        if snapshot.osPermissions != status {snapshot.osPermissions=status}
        for id in sessions.keys {
            let waiting=hasOSPermissionWait(id)
            if waiting {cancelCodexProgressCheck(id);codexProgressTrackers.removeValue(forKey:id);if sessions[id]?.codexProgressRecovery?.phase != .review {sessions[id]?.codexProgressRecovery=nil}}
            if osPermissionBlocked.contains(id) && !waiting {
                automationNeedsFreshScreen.insert(id);invalidateRemoteRead(id)
                if let host=sessions[id].flatMap({ScreenHost(kind:$0.terminal)}) {requestScreenRefresh(host, ids: [id])}
            }
            if waiting {osPermissionBlocked.insert(id)} else {osPermissionBlocked.remove(id)}
            sessions[id]?.osPermissionWaiting=osPermissionRequests.values.contains {!$0.isManagementApp && $0.isPending && $0.sessionID==id}
        }
    }
    public func refreshOSPermissions() async {
        guard !osPermissionScanning,!remoteInputStopped,sessions.values.contains(where:{$0.agent != .shell && $0.phase != .ended}) else {return}
        osPermissionScanning=true;defer {osPermissionScanning=false}
        osPermissionTransitions=osPermissionTransitions.filter {entry in guard let session=sessions[entry.value.sessionID] else {return false};return entry.value.until>Date() && session.phase != .ended && entry.value.source==osPermissionSource(session)}
        let epoch=osPermissionEpoch,service=osPermissionServices,targets=sessions.values.flatMap {$0.osPermissionPolicy?.targets ?? []}+osPermissionTransitions.values.map(\.target)
        do {
            let (scanned,launches)=try await Task.detached(priority:.utility) {
                let scan=try service.scan(targets)
                var launches=[String:OSPermissionLaunch]()
                for request in scan.requests where !request.isManagementApp {
                    if let target=request.requester {launches[request.immutableToken]=OSPermissionLaunch(target,services:service)}
                }
                return (scan,launches)
            }.value
            guard !Task.isCancelled,epoch==osPermissionEpoch,!remoteInputStopped else {return}
            let before=snapshot.osPermissions,now=Date(),seen=Set(scanned.requests.map(\.id))
            let previousLaunches=osPermissionLaunches
            if scanned.available {osPermissionLaunches=launches}
            for fresh in scanned.requests {
                var request=fresh
                request.managementApp=request.isManagementApp ? true:nil
                osPermissionSeen[request.id]=now
                if let previous=osPermissionRequests[request.id],previous.immutableToken==request.immutableToken {
                    request.phase=previous.phase;request.detail=previous.detail;request.observedAt=previous.observedAt
                    if previous.phase == .resolved {request.phase = .uncertain;request.detail="OS 권한창이 아직 열려 있습니다. 이전 조작을 반복하지 않고 Mac에서 직접 확인을 기다립니다."}
                } else if let saved=store.value("osPermissionReceipt:"+request.id),let decoded=try? JSONDecoder().decode(OSPermissionRequest.self,from:Data(saved.utf8)) {
                    osPermissionReceipts.insert(request.id);request.phase = decoded.phase == .resolved ? .resolved:.uncertain
                    request.detail="이 요청에는 이전 조작 기록이 있습니다. 자동으로 다시 누르지 않습니다. 원래 Mac에서 확인해주세요."
                    request.sessionID=decoded.sessionID
                }
                let token=request.immutableToken
                var launch=launches[token] ?? .unknown
                if let previous=previousLaunches[token],!previous.stillEnclosesSameAgent(as:launch) {
                    osPermissionLaunches[token]=previous
                    launch = .unknown
                }
                let claim=osPermissionClaims[request.id]
                let claimed=claim.flatMap { claim -> AgentSession? in
                    guard claim.token==token,let owner=sessions[claim.sessionID],owner.phase != .ended,
                          claim.source==osPermissionSource(owner),launch.matches(owner) else {return nil}
                    return owner
                }
                if let owner=claimed {request.sessionID=owner.id}
                else if request.action == .enableSetting,let target=request.requester {
                    let transitions=osPermissionTransitions.values.filter {$0.target==target && $0.kind==request.kind && $0.until>now && sessions[$0.sessionID].map(launch.matches)==true}
                    if transitions.count==1 {request.sessionID=transitions[0].sessionID;osPermissionClaims[request.id]=(transitions[0].sessionID,token,transitions[0].source)}
                } else if let target=request.requester {
                    let owners=sessions.values.filter { session in
                        guard session.phase != .ended,launch.matches(session) else {return false}
                        if case .agent = launch {return true}
                        return osPermissionPolicySources[session.id]==osPermissionSource(session) && session.osPermissionPolicy?.targets.contains(where:{$0.matches(target)})==true
                    }
                    if owners.count==1 {
                        let owner=owners[0]
                        request.sessionID=owner.id
                        if case .agent = launch,osPermissionPolicySources[owner.id] != osPermissionSource(owner) || owner.osPermissionPolicy?.targets.contains(where:{$0.matches(target)}) != true {
                            request.needsAppConfirmation=true
                        }
                    }
                }
                if request.isManagementApp {
                    request.sessionID=nil;osPermissionClaims.removeValue(forKey:request.id)
                    request.detail="AutoApprove 자체의 권한은 Mac에서 직접 설정해주세요. 이 대기는 다른 CLI의 승인 감지와 진행 확인을 막지 않습니다."
                } else if request.phase == .waiting {
                    if request.action == .manual {request.detail="Mac 사용자 인증이나 보호된 OS 조작이 필요합니다. 이 창은 Mac에서 직접 처리해주세요."}
                    else if request.requester==nil {request.detail="OS 요청 앱의 서명과 실행 신원을 확인하지 못해 자동 승인하지 않습니다."}
                    else if launch == .unknown {request.detail="요청 앱의 실행 경로를 확인할 수 없습니다. Mac에서 권한창을 확인해주세요."}
                    else if request.needsAppConfirmation==true {request.detail="이 세션이 실행한 앱입니다. 이번 요청만 연결하거나 앱을 등록하면 선택한 권한 정책이 적용됩니다."}
                    else if let id=request.sessionID,let session=sessions[id] {
                        request.detail=snapshot.paused ? "전체 일시정지 중입니다.":!session.automatic ? "이 세션의 자동 승인을 켜면 정책을 적용합니다.":session.osPermissionPolicy?.allowed.contains(request.kind)==true ? "이 세션의 허용 정책을 확인하고 있습니다.":"이 세션에서 \(request.kind.title) 권한을 허용하지 않았습니다."
                    } else {request.detail="요청 앱과 내용을 확인한 뒤 처리할 세션에 연결해주세요."}
                }
                osPermissionRequests[request.id]=request
            }
            for id in Array(osPermissionRequests.keys) where scanned.available && !seen.contains(id) {
                guard var old=osPermissionRequests[id] else {continue}
                if old.phase == .settings,!scanned.requests.contains(where:{$0.requester?.id==old.requester?.id && $0.kind==old.kind && $0.action == .enableSetting}) {
                    if osPermissionTransitions.values.contains(where:{$0.sessionID==old.sessionID && $0.target.id==old.requester?.id && $0.until>now}) {continue}
                    old.phase = .uncertain;old.detail="OS 설정의 원래 앱 스위치를 확인하지 못했습니다. Mac에서 권한과 앱 동작을 확인해주세요.";osPermissionRequests[id]=old;continue
                }
                if old.phase == .uncertain,old.action == .openSettings {continue}
                if old.phase != .resolved {
                    old.phase = .resolved;old.detail="원래 OS 권한창이 닫혔습니다. 원래 앱에서 접근 결과를 확인해주세요.";osPermissionRequests[id]=old
                }
                if now.timeIntervalSince(old.observedAt)>300 {osPermissionRequests.removeValue(forKey:id);osPermissionClaims.removeValue(forKey:id)}
            }
            var status=scanned;status.requests=[]
            if snapshot.osPermissions?.available != status.available || snapshot.osPermissions?.detail != status.detail {snapshot.osPermissions=status}
            publishOSPermissions()
            if before != snapshot.osPermissions {publish()}
            guard osPermissionActing==nil,!snapshot.paused,!scanned.requests.contains(where:{!$0.isManagementApp && $0.action == .manual && $0.isPending}) else {return}
            for request in osPermissionRequests.values.sorted(by:{$0.observedAt<$1.observedAt}) where request.phase == .waiting && seen.contains(request.id) {
                guard !request.isManagementApp,request.action != .manual,let id=request.sessionID,let original=sessions[id],let target=request.requester else {continue}
                let automationEpoch=automationRuntime.epoch(id)
                func policyAllowsInput() -> Bool {
                    guard !Task.isCancelled,epoch==osPermissionEpoch,automationRuntime.epoch(id)==automationEpoch,
                          !remoteInputStopped,!snapshot.paused,!settingPermission(request.kind,for:original.agent),!userInputHasPriority(id),
                          let current=sessions[id],current.automatic,current.phase != .ended,osPermissionSource(current)==osPermissionSource(original),
                          osPermissionPolicySources[id]==osPermissionSource(current),current.osPermissionPolicy?.revision==original.osPermissionPolicy?.revision,
                          current.osPermissionPolicy?.allowed.contains(request.kind)==true,osPermissionRequests[request.id]?.immutableToken==request.immutableToken,
                          osPermissionRequests[request.id]?.sessionID==id else {return false}
                    return current.osPermissionPolicy?.permits(request)==true || osPermissionClaims[request.id].map {
                        $0.sessionID==id && $0.token==request.immutableToken && $0.source==osPermissionSource(current)
                    }==true
                }
                guard policyAllowsInput(),!automaticInputBusy(id),!osPermissionReceipts.contains(request.id) else {continue}
                let reader=singleProcessReader
                let prepared = try await Task.detached(priority:.utility) {
                    guard try reader(original.pid).contains(where:{$0.pid==original.pid && $0.started==original.started && "/dev/"+$0.tty==original.tty && $0.agent==original.agent})
                    else {return nil as OSPermissionServices.PreparedApproval?}
                    return try service.prepareApproval(request,target)
                }.value
                guard let prepared,policyAllowsInput(),!automaticInputBusy(id),osPermissionRequests[request.id]?.phase == .waiting,
                      !osPermissionReceipts.contains(request.id) else {continue}
                osPermissionActing=request.id;defer {osPermissionActing=nil}
                var event=AuditEvent(sessionID:id,summary:"OS 권한 정책 승인 · "+request.kind.title,outcome:"허용 입력 전 확인",source:"세션 OS 권한 정책",context:AuditContext(session:original),request:request.content)
                guard log(event) else {continue}
                var receipt=request;receipt.phase = .uncertain;receipt.detail="조작 시작 기록이 있습니다. 결과 미확인 시 자동 반복하지 않습니다."
                try store.set("osPermissionReceipt:"+request.id,String(decoding:JSONEncoder().encode(receipt),as:UTF8.self));osPermissionReceipts.insert(request.id)
                osPermissionRequests[request.id]?.phase = .approving
                let delivery=prepared { [self] in
                    guard policyAllowsInput(),let live=try? singleProcessReader(original.pid),
                          live.contains(where:{$0.pid==original.pid && $0.started==original.started && "/dev/"+$0.tty==original.tty && $0.agent==original.agent}) else {return false}
                    return verifiedOSPermissionLaunch(request,session:original)
                }
                switch delivery {
                case .sent:
                    receipt.phase=request.action == .openSettings ? .settings:.submitted
                    if request.action == .openSettings,let target=request.requester {osPermissionTransitions[request.id] = .init(target:target,kind:request.kind,sessionID:id,source:osPermissionSource(original),until:Date().addingTimeInterval(30))}
                    if request.action == .enableSetting {osPermissionTransitions=osPermissionTransitions.filter {!($0.value.target==request.requester && $0.value.kind==request.kind && $0.value.sessionID==id)}}
                    receipt.detail=request.action == .openSettings ? "OS 설정을 열었습니다. 같은 앱의 허용 스위치를 확인합니다. 인증이 필요하면 Mac에서 직접 처리해주세요.":"OS 권한 허용 입력을 한 번 전달했습니다. 권한창과 원래 앱의 결과를 확인합니다."
                    event.outcome=request.action == .openSettings ? "OS 설정 열기 전달":"OS 허용 입력 전달"
                case .unavailable(let message):receipt.phase = .uncertain;receipt.detail=message;event.outcome="OS 입력 미전달 · 확인 필요"
                case .uncertain(let message):receipt.phase = .uncertain;receipt.detail=message;event.outcome="OS 입력 결과 미확인"
                }
                osPermissionRequests[request.id]=receipt
                try store.set("osPermissionReceipt:"+request.id,String(decoding:JSONEncoder().encode(receipt),as:UTF8.self));_ = log(event)
                publishOSPermissions();publish();break
            }
        } catch {
            var status=snapshot.osPermissions ?? .init();status.available=false;status.detail="OS 권한 연결 확인 실패: "+String(error.localizedDescription.prefix(500))
            if snapshot.osPermissions != status {snapshot.osPermissions=status;publish()}
        }
    }
}
