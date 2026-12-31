import Foundation
import AppKit
import Combine
import CoreGraphics
import TerminalInputSupport

private struct ScreenAnalysisStorageKey: Hashable {
    let address: UInt
    let byteCount: Int
    let agent: String
}

@MainActor public final class ApprovalEngine: ObservableObject {
    @Published public internal(set) var snapshot: EngineSnapshot {
        didSet { remoteDashboardRevision &+= 1; remoteInventoryChanges.notify() }
    }
    @Published public private(set) var initialDiscoveryComplete = false
    @Published public private(set) var webStatus = RemoteNetworkStatus()
    @Published public internal(set) var tunnelStatus = RemoteTunnelStatus()
    public let tunnelToolChanges = PassthroughSubject<Void, Never>()
    var tunnelController: RemoteTunnelController?
    var relayController:CloudflareRelayController?
    var tunnelRestoreAttempted = false
    var tunnelSetupID: UUID?
    var tunnelStartEpoch = UUID()
    var tunnelRefreshTask:Task<Bool,Error>?
    @Published public internal(set) var cloudflareStatus=CloudflareSetupStatus()
    var cloudflareClient:CloudflareOnboarding?
    let cloudflareServices:CloudflareServices
    let workersServices:CloudflareWorkersServices,relayServices:CloudflareRelayServices
    var workersClient:CloudflareWorkersOnboarding?
    var cloudflareSetupProvider:RemoteTunnelProvider = .managed
    @Published public internal(set) var tunnelPINConfigured=false
    var tunnelPINSetupID:UUID?
    @Published public private(set) var lanUpdate = LANUpdateStatus() {
        didSet { remoteDashboardRevision &+= 1; remoteInventoryChanges.notify() }
    }
    private(set) var remoteDashboardRevision: UInt64 = 0
    let remoteInventoryChanges = RemoteTerminalChangeSignal()
    public lazy var appUpdates = AppUpdates(engine: self, services: publishedUpdateServices)
    lazy var updateReceiver = LANUpdateReceiver(engine: self)
    func installationNodeID() throws -> String {
        if let id = store.value("webNodeID"), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString; try store.set("webNodeID", id); return id
    }
    public var finishLANUpdate: @MainActor () -> Void = {}
    private var lanUpdateSleepTransferred = false

    func prepareLANUpdateExit() {
        keepAwakeSwitch.transferNow()
        lanUpdateSleepTransferred = true
    }
    public private(set) var webService: RemoteNetworkService?
    private let launchLoopbackOnly: Bool
    /// Shared-computer mode: the web server listens only on this Mac, and LAN
    /// discovery, peer links, LAN updates and external tunnels stay off.
    @Published public private(set) var networkIsolated = false
    private var webLoopbackOnly: Bool { launchLoopbackOnly || networkIsolated }
    let nativeKeyboardActivity:NativeKeyboardActivity
    let publishedUpdateServices:PublishedUpdateServices
    public let managedPTY: ManagedPTYManager
    public let codexDiagnostics:CodexDiagnostics
    let diagnosticEnvironment:@Sendable(ProcessRecord)->[String:String]?
    var diagnosticRequestIntents:[String:String]=[:]
    var diagnosticCollectingRequest:String?
    var diagnosticPreparations:[String:CodexDiagnosticJob]=[:]
    var diagnosticPreparationTask:Task<Void,Never>?
    var latestDiagnosticRequestID:String?
    public var agentAccounts=AgentAccounts() {didSet {configureNativeCodexLogin()}}
    let accountPINReader=RemoteAccountPINReader()
    public let webQuestions = WebQuestionInbox()
    public let testScreens: TestScreenSharing
    public let backgroundDesktop = BackgroundDesktopController()
    /// On by default: Claude's focus-taking computer-use calls are redirected to the background desktop tools.
    public var backgroundComputerUseGuard: Bool { store.value("backgroundComputerUseGuard") != "false" }
    public func setBackgroundComputerUseGuard(_ enabled: Bool) throws { try store.set("backgroundComputerUseGuard", enabled ? "true" : "false") }
    private let tmuxRelay = TmuxRelay()
    private var ptyAutomatic: [String: Bool] = [:]
    private var ptyLifecycleObservers: [String: (terminal: ManagedPTY, token: UUID)] = [:]
    struct RemoteOrcaBinding: Equatable, Sendable {
        let runtimeID: String
        let ptyID: String
        let incarnationID: String
        let ownerPID: Int32
        init(_ snapshot: OrcaTerminalSnapshot) {
            runtimeID = snapshot.runtimeID; ptyID = snapshot.ptyID; incarnationID = snapshot.incarnationID
            ownerPID = snapshot.ownerPID
        }
        var token: String { PromptDetector.fingerprint(runtimeID + "\u{0}" + ptyID + "\u{0}" + incarnationID + "\u{0}" + String(ownerPID)) }
    }
    struct RemoteObservedScreen: Sendable {
        var raw: String
        var generation: String
        var observedAt: Date
        var appearance: TerminalAppearance? = nil
        var cursor: TerminalCursor? = nil
        var orcaBinding: RemoteOrcaBinding? = nil
        var display: TerminalTextSnapshot? = nil
        // Only while Session status covers an observed empty welcome pane.
        var welcomeUnderStatus: String? = nil
    }
    final class RemoteScreenRead {
        let token: UUID
        let target: ScreenTarget
        let generation: String
        let task: Task<RemoteObservedScreen, Error>
        var observedAt: Date?
        var sourceRevision: UInt64?
        var activeReaders = 0
        init(token: UUID, target: ScreenTarget, generation: String, task: Task<RemoteObservedScreen, Error>) {
            self.token = token; self.target = target; self.generation = generation; self.task = task
        }
    }
    private static let remoteReadCacheLifetime: TimeInterval = 0.6
    var remoteScreenReads: [String: RemoteScreenRead] = [:]
    struct RemoteInitialRead { var read: RemoteScreenRead; var waiters: Set<UUID> }
    var remoteInitialReads: [String: RemoteInitialRead] = [:]
    public let screenModelChanges = PassthroughSubject<Void, Never>()
    struct ObservedModel {
        var value: SessionGroupModelSettings
        let generation: String
        let conversation: String?
    }
    var observedModels: [String: ObservedModel] = [:]
    var appliedModels: [String: ObservedModel] = [:]
    var textObservationFlights: [String: (key: TextObservationKey, flight: TextObservationFlight)] = [:]
    var textObservationFrames: [String: (key: TextObservationKey, source: TextObservationSource, screen: TerminalScreen, date: Date)] = [:]
    var remoteMonitorFrames: [String: RemoteObservedScreen] = [:]
    private var claudeFeedbackDismissals: [String: (identity: String, token: UUID)] = [:]
    var remoteObservedScreens: [String: RemoteObservedScreen] = [:]
    var remoteTerminalChanges: [String: RemoteTerminalChangeSignal] = [:]
    var remoteFrames: [String: (frame: RemoteTerminalFrame, raw: String, generation: String, usesRawPresentation: Bool, orcaBinding: RemoteOrcaBinding?, nativeBinding: NativeBridgeBinding?, agent: AgentKind)] = [:]
    private var nextRemoteFramePruneAt: TimeInterval = 0
    let orcaSnapshotReader: (@Sendable (String) async throws -> OrcaTerminalSnapshot)?
    var remoteOrcaBindings: [String: (targetGeneration: String, binding: RemoteOrcaBinding)] = [:]
    var remoteInputSessions = Set<String>()
    private var remotePTYInput = Set<String>()
    private var ptySessionBindings: [String: String] = [:]
    private var ptyContinuations: [String: (source: String, conversation: String?, ptyID: String)] = [:]
    private var ptyContinuationTasks: [String: Task<ManagedPTYDescriptor, Error>] = [:]
    var automaticInputSessions = Set<String>()
    // API responses and terminal navigation share the same session reservation.
    // An old completion must never release a newer request's reservation.
    private var codexServerInputReservations: [String: String] = [:]
    let automationRuntime = AutomationRuntime()
    var automationNeedsFreshScreen = Set<String>()
    private struct ResetApprovalReceipt {
        let dispatchID: UUID
        let generation: String
        let requestIdentity: String
    }
    private var childApprovalReceipts: [String: CodexChildApprovalNavigation.Receipt] = [:]
    var automaticPreferenceRevision: [String: UInt64] = [:]
    private var resetApprovalReceipts: [String: ResetApprovalReceipt] = [:]
    var guardDecisionCounts: [String: [String: Int]] = [:]
    private var lastScreenGuard: [String: String] = [:]
    var systemSafetyStates: [String: SystemSafetyState] = [:]
    var systemSafetyTasks: [String: UUID] = [:]
    let osPermissionServices:OSPermissionServices
    private let osPermissionMonitoringEnabled:Bool
    private var osPermissionOwnerObservers: [NSObjectProtocol] = []
    private var wakeObservers: [NSObjectProtocol] = []
    private var osPermissionTask:Task<Void,Never>? {
        didSet { monitoring.set(.osPermissions, active: osPermissionTask != nil) }
    }
    var osPermissionScanning=false
    var osPermissionRequests:[String:OSPermissionRequest]=[:]
    var osPermissionLaunches:[String:OSPermissionLaunch]=[:]
    var osPermissionClaims:[String:(sessionID:String,token:String,source:String)]=[:]
    var osPermissionPolicySources:[String:String]=[:]
    var osPermissionReceipts:Set<String>=[]
    var osPermissionSeen:[String:Date]=[:]
    var osPermissionBlocked=Set<String>()
    var osPermissionActing:String?
    var osPermissionEpoch=UUID()
    struct GroupPolicyEdit {
        let sessions: Set<String>
        let agents: Set<AgentKind>
        let kinds: Set<OSPermissionKind>
        var superseded: [String: Set<OSPermissionKind>] = [:]
    }
    var groupPolicyEdits: [UUID: GroupPolicyEdit] = [:]
    func settingSessionPolicy(_ id: String) -> Bool {
        groupPolicyEdits.values.contains { $0.sessions.contains(id) }
    }
    func settingPermission(_ kind: OSPermissionKind, for agent: AgentKind) -> Bool {
        groupPolicyEdits.values.contains { $0.agents.contains(agent) && $0.kinds.contains(kind) }
    }
    struct OSPermissionTransition {var target:OSPermissionTarget;var kind:OSPermissionKind;var sessionID:String;var source:String;var until:Date}
    var osPermissionTransitions:[String:OSPermissionTransition]=[:]
    var remoteInputUntil: [String: Date] = [:]
    var remoteStreams: [String: (generation: String, token: String, identity: TTYInputIdentity?)] = [:]
    var remoteFrameSequence = 0
    var nativeWindowCaptures: [ScreenHost: TerminalWindowCapture] = [:]
    var verifiedWindowCaptures: [String: TerminalWindowCapture] = [:]
    var bridgeWindowCaptures: [String: (binding: NativeBridgeBinding, capture: TerminalWindowCapture)] = [:]
    private let requestTerminalKeyboardPermission: @MainActor @Sendable () -> Void
    let terminalInputAvailable: @Sendable () -> Bool
    let terminalInputIdentity: @Sendable (Int32) -> TTYInputIdentity?
    let bridgeOwnerBundle: @MainActor @Sendable (Int32) -> String?
    struct NativeBridgeBinding: Equatable, Sendable {
        var peerID: String
        var terminalID: String
        var generation: String
        var ownerPID: Int32
        var ownerBundleID: String
        var terminalName: String
        var windowToken: String
        var selected: Bool
    }
    var remoteInputStopped = false
    var remoteInputReplies: [String: (peerID: String, continuation: CheckedContinuation<Bool, Error>)] = [:]
    var remoteRevealReplies: [String: (peerID: String, terminalID: String, continuation: CheckedContinuation<String?, Error>)] = [:]
    public let paths: AppPaths
    let store: AuditStore
    let claudeRegistryReader: @Sendable ([ProcessRecord]) -> [ClaudeSessionRegistration]
    let processReader: @Sendable () throws -> [ProcessRecord]
    // Explicit internal seam for owned native CLI fixtures. Production always
    // resolves the original OpenAI executable and the connected daemon.
    var codexAttachmentRuntime: @Sendable (CodexSessionLaunch,String,CodexSessionAttachment.ExecutionMode) async throws ->CodexCLIContext = {
        try await $0.reconnectionContext(home:$1,mode:$2)
    }
    let codexGroupReader: @Sendable (ProcessRecord) throws -> CodexThreadLocation?
    var codexDirectories: [String: CodexSessionDirectory] = [:]
    var codexDirectoryReader: @Sendable () -> CodexSessionDirectoryReader = { .transport() }
    let codexGroupEnvironment: @Sendable (ProcessRecord) -> [String: String]?
    let groupModelSettingsReader: @Sendable ([SessionGroupLiveSession]) -> [String: SessionGroupModelSettings]
    let profileExecutionSettingsReader: @Sendable (SessionGroupLiveSession) -> TerminalProfileExecutionSettings?
    let groupTranscriptReader: SessionGroupModelSettingsReader
    var groupRecoveryAt = Date.distantPast
    let groupClaudeCompletionReader: @Sendable (SessionGroupLiveSession, Date, String) -> WorkCompletion?
    let terminalProcessReader: @Sendable (String, Int32) throws -> [ProcessRecord]
    let usesNativeGroupProcessReader: Bool
    let groupProcessReader: @Sendable (Set<Int32>) throws -> [ProcessRecord]
    let singleProcessReader: @Sendable (Int32) throws -> [ProcessRecord]
    let discoveryReader: @Sendable () throws -> [ProcessRecord]
    private var workingDirectoriesBySession: [String: String] = [:]
    private var workingDirectoryReadAt: [String: TimeInterval] = [:]
    let remoteProcessVerifier: @Sendable (AgentSession) throws -> Bool
    var registeredBackgroundClaude = Set<String>()
    var claudeParents: [String: String] = [:]
    var recoveredClaudeStates = Set<String>()
    var claudeHookObservedAt: [String: Date] = [:]
    /// Status Claude registered for each interactive process ("idle", "busy", "waiting", "shell").
    private var claudeInteractiveActivity: [String: ClaudeSessionActivity] = [:]
    private var claudeRegistryStatus: [String: String] = [:]
    struct LiveClaudeHook {
        var request: ClaudeHookRequest
        var receipt: ClaudeHookReceipt
        var lastContact: Date
        var questionEditing = false
    }
    var liveClaudeHooks: [String: LiveClaudeHook] = [:] {
        didSet { monitoring.set(.claudeHooks, active: !liveClaudeHooks.isEmpty) }
    }
    var projectedClaudeApprovalSessionIDs = Set<String>()
    var claudeHookSignals: [String: RemoteTerminalChangeSignal] = [:]
    private var claudeHookWaitTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:] {
        didSet { monitoring.set(.hookWait, active: !claudeHookWaitTasks.isEmpty) }
    }
    private var parentSaveFailed = false
    private let codexQuestions = CodexQuestionCollector()
    private var codexCompletions = CodexCompletionTracker()
    var codexTurns: [String: (state: CodexTurnState, observedAt: Date)] = [:]
    private var retainedDiscoverySessionIDs: Set<String>?
    private var retainedTmuxHandles: Set<String>?
    var claudeWorkIDs: [String: String] = [:]
    let questionTransport: CodexReplyTransport
    let codexQueue: CodexQueueTransport
    var conversationListReads: [CodexConversationScope: Task<[CodexQueueConversation], Error>] = [:]
    private var codexApprovalTasks:[String:Task<Void,Never>]=[:] {
        didSet { monitoring.set(.codexApprovals, active: !codexApprovalTasks.isEmpty) }
    }
    private var childParentLookup: [String: Date] = [:]
    private var codexApprovalEpochs:[String:UUID]=[:]
    private let codexStatusObserver = CodexStatusObserver()
    let codexApprovalDaemon = CodexApprovalDaemonClient()
    private var codexStatusHomes: [String: String] = [:]
    private var codexApprovalSignals: [String: RemoteTerminalChangeSignal] = [:]
    private enum FencedCodexThreadBinding: Equatable {
        case bound(String)
        case unbound
        case conflicted
    }
    private struct VerifiedFencedCodexApproval {
        let token: UUID
        let generation: String
        let dialogIdentity: String
        let requestIdentity: String
        let verifiedAt: Date
        let target: CodexReplyTarget
        var rootThreadID: String { target.threadID.lowercased() }
        let boundThreadID: String?
        let verification: FencedCodexVerification
        let lease: FencedCodexApprovalLease
    }
    private static let fencedCodexVerificationTTL: TimeInterval = 30
    private var verifiedFencedCodexApprovals: [String: VerifiedFencedCodexApproval] = [:]
    private var fencedCodexVerificationTasks: [String: (token: UUID, generation: String, dialogIdentity: String, task: Task<Void, Never>)] = [:]
    private var fencedCodexCheckCooldown: [String: (generation: String, dialogIdentity: String, until: Date)] = [:]
    private var loggedFencedCodexHold: [String: String] = [:]
    private var canVerifyFencedCodex: Bool {
        guard codexQueue.corroborateFencedApproval != nil else { return false }
        return usesLiveDiagnosticTargets || !codexQueue.isLiveFencedApprovalCheck
    }
    private let codexConversation:CodexConversationTransport
    let codexGoals:CodexGoalTransport
    private let codexSubagentGoals:CodexSubagentGoalServices
    var changingGoals=Set<String>()
    var changingGoalThreads=Set<String>()
    var cohortRestartCoordinator:CodexCohortRestart?
    var cohortExecutionTasks:[UUID:Task<CodexCohortRestartState,Error>]=[:]
    @Published public private(set) var codexHoldRevision: UInt64 = 0
    var cohortHeldSessionIDs=Set<String>() { didSet { if oldValue != cohortHeldSessionIDs { codexHoldRevision &+= 1 } } }
    var nextCohortRecovery=Date.distantPast
    var cohortRecoveryScheduled=Set<UUID>()
    var officialAttachmentHomes=Set<String>()
    var officialAttachmentRetryAfter:[String:Date]=[:]
    private var goalRecoveryTask:Task<Void,Never>?
    private var nextGoalRecovery=Date.distantPast
    private var recoveringGoalIntents=false
    var groupBlockedGoals = Set<String>()
    var manualGoalHoldCache:[String:String]=[:]
    private var clearingCodexQueues = Set<String>()
    var replyingQuestions = Set<String>()
    private var questionWriters: [String: RemoteTerminalChangeSignal] = [:]
    var sendingMessages = Set<String>()
    struct GroupTaskBadge {
        var task: SessionGroupBadge.TaskState?
        var pendingReports = 0
    }
    var groupTaskBadges: [UUID: [UUID: GroupTaskBadge]] = [:]
    var groupOrchestrationCache: SessionGroupOrchestration? {
        didSet {
            var next: [UUID: [UUID: GroupTaskBadge]] = [:]
            for item in groupOrchestrationCache?.assignments ?? [] where item.status != .superseded {
                let task: SessionGroupBadge.TaskState?
                switch item.status {
                case .working: task = item.question.map { $0.isPermission ? .approval : .question } ?? .working
                case .completed: task = .reporting
                default: task = nil
                }
                next[item.groupID, default: [:]][item.workerMemberID, default: GroupTaskBadge()].task = task
                if item.status == .completed || (item.status == .working && item.question != nil && item.question?.reportedAt == nil) {
                    next[item.groupID, default: [:]][item.parentMemberID, default: GroupTaskBadge()].pendingReports += 1
                }
            }
            groupTaskBadges = next
        }
    }
    var groupWorkerActions = Set<String>()
    var submittingGroupQueue: [UUID: UUID] = [:]
    var groupDeliveryTask: Task<Void, Never>? {
        didSet { monitoring.set(.groupDelivery, active: groupDeliveryTask != nil) }
    }
    var groupMailboxStore: SessionGroupMailbox?
    var groupWaitTimer: Task<Void, Never>?
    let groupMailboxSignal = RemoteTerminalChangeSignal()
    // A new transition during an awaited delivery must survive settlement of the old one.
    var groupMailboxIdleSessions: [String: (generation: UUID, retryAt: Date)] = [:]
    var groupMailboxLastFailure: (reason: String, at: Date)?
    var clearingMessageGroups = Set<UUID>()
    var messageClearRevisions: [UUID: UUID] = [:]
    var groupMailboxTask: Task<Void, Never>? {
        didSet { monitoring.set(.mailbox, active: groupMailboxTask != nil) }
    }
    var activeGroupMailboxMessages: Set<UUID> = []
    var claudeGroupPrompts: [String: (prompt: String, turn: String)] = [:]
    var groupMailboxDelegations: [UUID: (sessionID: String, prompt: String, at: Date, context: String)] = [:]
    public var groupMailboxPollInterval: TimeInterval = 5
    public let groupMessageTTLChanges = PassthroughSubject<Void, Never>()
    public static let groupMessageTTLMinutesRange = 1...10_080
    public var groupMessageTTLMinutes: Int {
        guard let raw = store.value("groupMessageTTLMinutes"), let minutes = Int(raw),
              Self.groupMessageTTLMinutesRange.contains(minutes) else { return 120 }
        return minutes
    }
    public func setGroupMessageTTLMinutes(_ minutes: Int) throws {
        guard Self.groupMessageTTLMinutesRange.contains(minutes) else {
            throw AppError.message("그룹 메시지 만료 시간은 1~10,080분으로 지정해주세요.")
        }
        try store.set("groupMessageTTLMinutes", String(minutes))
        groupMessageTTLChanges.send()
        scheduleGroupMailboxDelivery()
    }
    public var groupMailboxReminderInterval: TimeInterval = 120
    /// Retry timer for a message held because its recipient is busy; the idle signal normally comes first.
    public var groupMailboxHeldFallback: TimeInterval = 40
    /// How often the loop parks messages for removed members and tells senders about stalled messages.
    public var groupMailboxHousekeepingInterval: TimeInterval = 60
    var groupHousekeepingAt = Date.distantPast
    /// How long a typed group message may go unobserved before the engine looks for proof of loss.
    public var groupMailboxReceiptGrace: TimeInterval = 60
    /// Typings without an observed receipt before a message is parked as undelivered.
    public var groupMailboxDirectAttemptLimit = 3
    /// How long an agent's message may wait without being typed before its sender is told once.
    public var groupStallNoticeAfter: TimeInterval = 600
    var sessionRestartTasks: [String: Task<Void, Never>] = [:]
    /// Conversation IDs read the way session groups read them, once per restart request.
    /// Exiting a CLI, opening a tab and typing the resume command happen for one session at a time:
    /// Terminal opens one tab at a time, and parallel typing missed its input deadlines.
    var restartTerminalOwners: [String: String] = [:]
    var mcpInitializations: [String: (owner: String, at: Date)] = [:]
    /// How long a restarted CLI may take to accept input, and how long it must stay idle before the resume line is typed.
    public var restartResumeWait: TimeInterval = 90, restartResumeSettle: TimeInterval = 2
    /// Reads a CLI's original arguments for a restart. Tests replace it; it never runs for other processes.
    public var processArgumentsReader: @Sendable (ProcessRecord) -> [String]? = { ProcessEnvironment.arguments($0) }
    public var processPathReader: @Sendable (ProcessRecord) -> String? = { ProcessEnvironment.executablePath($0) }
    /// Ends a CLI for a restart. A signal needs no terminal input, which a changing screen can reject.
    package var repairClaudeMCPRegistration: @Sendable (String, String, [String: String]) throws -> Void = { try ClaudeMCPRegistration.repair(executable: $0, cwd: $1, environment: $2) }
    public var processTerminator: @Sendable (ProcessRecord) -> Bool = { kill($0.pid, SIGTERM) == 0 }
    var sessionGroupBadges: [String: SessionGroupBadge] = [:]
    var groupBadgeTask: Task<Void, Never>?
    var groupBadgeRefreshPending = false
    private var groupBadgeSessionIDs: Set<String> = []
    var groupBadgeRefreshedAt = Date.distantPast
    // Retired provider IDs belong to this exact process lifetime. A confirmed
    // SessionStart (including an explicit resume) may select one again.
    var retiredProviderIDs: [String: Set<UUID>] = [:]

    func noteProviderTransition(_ runtime: String, previous: String?, current: String) {
        guard let next = UUID(uuidString: current) else { return }
        retiredProviderIDs[runtime]?.remove(next)
        if let old = previous.flatMap(UUID.init(uuidString:)), old != next {
            retiredProviderIDs[runtime, default: []].insert(old)
            groupConversationStarts[runtime] = (current.lowercased(), Date())
            groupConnectionObservation = nil
        }
    }

    func retiredProviderEvent(_ runtime: String, _ id: String) -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        return retiredProviderIDs[runtime]?.contains(uuid) == true
    }

    var groupConversationStarts: [String: (id: String?, since: Date)] = [:]
    // Presentation only. Never persisted, used for targeting, or copied into a profile.
    var codexConnectionIndicators: [String: CodexConnectionIndicator] = [:]
    var tabConversationTask: Task<Void, Never>?
    var tabConversationRetryAfter: [String: Date] = [:]
    private let profileAutosaveQueue = DispatchQueue(label: "AutoApprove.profile-autosave", qos: .utility)
    var profileClearOrigins: [String: (id: String, at: Date)] = [:]
    private var profileClearReads: [String: Task<Void, Never>] = [:]
    var profileStore: TerminalProfileStore { TerminalProfileStore(directory: paths.directory.appendingPathComponent("session-profiles")) }

    /// Publish the verified replacement to the same runtime that owned the
    /// write. A new conversation does not grant a new approval binding.
    func recordClearedConversation(_ target: SessionGroupClearTarget, member: SessionGroupMember,
                                   at: Date) -> SessionGroupLiveSession? {
        let runtime = target.runtimeID
        guard let current = sessions[runtime], current.phase != .ended, target.identifies(current),
              let next = target.afterID.flatMap(UUID.init(uuidString:)),
              let old = UUID(uuidString: target.beforeID), old != next,
              member.runtimeID == runtime, member.agent == current.agent,
              member.providerHome == nil || member.providerHome == target.providerHome,
              UUID(uuidString: member.conversationID) == next else { return nil }
        let id = next.uuidString.lowercased()
        let previous = Set([target.beforeID, target.savedID].compactMap(UUID.init(uuidString:)))
        if current.agent == .codex {
            profileConversationQueries.removeValue(forKey: runtime)
            profileConversations.removeValue(forKey: runtime)
            if let thread = questionThreadBySession[runtime].flatMap(UUID.init(uuidString:)), previous.contains(thread) {
                questionThreadBySession.removeValue(forKey: runtime)
                sessions[runtime]?.queuedQuestions = nil
                sessions[runtime]?.codexQuestionsObservedAt = nil
            }
            if let origin = profileClearOrigins[runtime], let uuid = UUID(uuidString: origin.id), previous.contains(uuid) {
                profileClearOrigins.removeValue(forKey: runtime)
                profileClearReads.removeValue(forKey: runtime)?.cancel()
            }
            groupMCPIdentities = groupMCPIdentities.filter {
                $0.value.runtimeID != runtime || $0.value.home != target.providerHome || $0.value.conversationID != old
            }
        } else if current.providerID == nil || current.providerID.flatMap(UUID.init(uuidString:)).map({ previous.contains($0) }) == true {
            if current.agent == .agy, current.providerID != id {
                pruneAgyCleanSessions(forSessionID: runtime, preservingConversationID: id)
                revokeAgyLease(runtime)
            }
            noteProviderTransition(runtime, previous: current.providerID ?? target.beforeID, current: id)
            sessions[runtime]?.providerID = id
        }
        let session = sessions[runtime] ?? current
        var live = SessionGroupLiveSession(session: session, conversationID: id, providerHome: target.providerHome)
        live.tabShell = member.tabShell
        if let directory = codexDirectories[runtime], directory.id == next, !directory.retired,
           directory.home == target.providerHome {
            live.codexDirectory = directory
        }
        groupStatusIdentities[runtime] = GroupStatusIdentity(session: session, conversationID: id, home: target.providerHome,
                                                             contradictedRollout: old)
        if current.agent == .codex {
            transitionCodexConversation(runtime, to: next, at: at)
            live.session = sessions[runtime] ?? current
        } else { groupConversationStarts[runtime] = (id, at) }
        updateCodexConnectionIndicator(&live)
        groupConnectionObservation = nil
        clearFencedCodexVerification(runtime)
        rememberCodexDirectories([live])
        if current.agent == .codex { reconcileCodexApprovalTasks() }
        return live
    }

    func autosaveClearedConversation(_ live: SessionGroupLiveSession, previous: [String],
                                            groupID: UUID? = nil, memberID: UUID? = nil, at: Date = Date(),
                                            restoredSettings: TerminalProfileExecutionSettings? = nil) {
        let store = profileStore, read = profileExecutionSettingsReader
        profileAutosaveQueue.async { [weak self] in
            do { try store.autosaveAfterClear(live, previousIDs: previous, groupID: groupID, memberID: memberID, occurredAt: at) { session in
                var settings = read(session) ?? .init()
                if let restoredSettings { settings = restoredSettings.fillingMissing(from: settings) }
                return settings.isEmpty ? nil : settings
            } }
            catch {
                let reason = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.log(AuditEvent(sessionID: live.id, summary: "초기화 후 세션 프로필 저장", outcome: reason, source: "세션 프로필"), session: live.session)
                }
            }
        }
    }

    private func observeManualCodexClear(_ session: AgentSession) {
        let leader = (try? SessionGroupStore(directory: paths.directory).load())?.lazy.flatMap { group in
            group.members.filter { group.isLeader($0.id) && $0.runtimeID == session.id && $0.agent == .codex }
        }.first
        guard leader != nil || (try? profileStore.autosaveProfileID()) != nil,
              let previous = groupStatusIdentities[session.id]?.conversationID ?? profileConversations[session.id]?.id.uuidString ??
                groupConversationStarts[session.id]?.id ?? groupMCPIdentity(for: session, home: nil)?.conversationID?.uuidString ??
                session.codexApprovalBinding?.threadID ?? questionThreadBySession[session.id] ?? leader?.conversationID,
              UUID(uuidString: previous) != nil else { return }
        let runtime = session.id, at = Date()
        profileClearOrigins[runtime] = (previous, at)
        profileClearReads[runtime]?.cancel()
        // Most clears publish the new ID immediately. A delayed rollout can also
        // be consumed by the next ordinary metadata observation after these reads.
        profileClearReads[runtime] = Task { [weak self] in
            defer { if self?.profileClearOrigins[runtime]?.at == at { self?.profileClearReads[runtime] = nil } }
            for delay in [1, 3, 10] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, self.profileClearOrigins[runtime]?.at == at, self.sessions[runtime]?.phase != .ended else { return }
                _ = try? await self.readSessionGroupSessions(runtimeID: runtime, reconcile: false)
            }
        }
    }

    func finishManualProfileClear(_ live: SessionGroupLiveSession) {
        guard let origin = profileClearOrigins[live.id], !live.providerIdentityAmbiguous,
              let next = live.conversationID.flatMap(UUID.init(uuidString:)), next != UUID(uuidString: origin.id) else { return }
        do {
            if try !scheduleObservedLeaderModelClear(live, before: origin.id, at: origin.at) {
                autosaveClearedConversation(live, previous: [origin.id], at: origin.at)
            }
        } catch {
            log(AuditEvent(sessionID: live.id, summary: "그룹장 초기화 후 모델 복구", outcome: error.localizedDescription, source: "세션 그룹"), session: live.session)
            return
        }
        if groupConversationStarts[live.id]?.id != next.uuidString.lowercased() {
            transitionCodexConversation(live.id, to: next, at: origin.at)
        }
        profileClearOrigins.removeValue(forKey: live.id)
        profileClearReads.removeValue(forKey: live.id)?.cancel()
    }

    struct GroupStatusScreen {
        var raw: String
        var observedAt: Date
        var activity: ActivityObservation?
    }
    var groupReadScreens: [String: GroupStatusScreen] = [:]
    var groupConnectionObservation: (at: Date, sessions: [SessionGroupLiveSession])?
    /// Sessions whose next choice input is a parent's delegated permission answer.
    var groupDeletionHooks: [String: GroupDeletionHook] = [:]
    var groupHookRisk: [String: SystemCommandRisk] = [:]
    var delegatedPermissionInputs: Set<String> = []
    var groupQuestionSeen: [UUID: (id: String, since: Date)] = [:]
    /// How long a worker must stay on the same choice question before its parent is asked.
    public var groupQuestionGrace: TimeInterval = 8
    /// How often group reports, questions and approval requests are checked. Tests shorten it.
    public var groupDeliveryInterval: TimeInterval = 2
    private var readableQuestionSessions = Set<String>()
    var questionThreadBySession: [String: String] = [:]
    private var restoredQuestionIDs = Set<String>()
    private var questionAutomationOverrides: [String: QuestionAutomation.Phase] = [:]
    private struct QuestionConfirmationKey: Hashable {
        let sessionID: String
        let title: String
        let options: [String]
        let multiSelect: Bool
        init(sessionID: String, question: QueuedQuestion) {
            self.sessionID = sessionID; title = question.title; options = question.options; multiSelect = question.multiSelect ?? false
        }
    }
    private struct QuestionConfirmationCache {
        private var detected: [QuestionConfirmationKey: AutomaticQuestionDecision] = [:]
        private var checked = Set<QuestionConfirmationKey>()
#if DEBUG
        private(set) var detectionCount = 0
#endif
        mutating func confirmation(sessionID: String, question: QueuedQuestion) -> AutomaticQuestionDecision? {
            let key = QuestionConfirmationKey(sessionID: sessionID, question: question)
            if checked.contains(key) { return detected[key] }
            checked.insert(key)
#if DEBUG
            detectionCount += 1
#endif
            let result = AutomaticQuestionDecision.detect(question)
            if let result { detected[key] = result }
            return result
        }
    }
#if DEBUG
    public private(set) var debugQuestionConfirmationDetections = 0
#endif
    private struct PersistedQuestionSettings {
        var dismissalLoaded = false
        var dismissed = false
        var automationLoaded = false
        var automation: QuestionAutomation.Phase?
    }
    private var persistedQuestionSettings: [String: PersistedQuestionSettings] = [:]
    private static let persistedQuestionSettingsLimit = 2_048
    private var cachedDuplicateQuestionIDsBySession: [String: Set<String>] = [:]
    private var duplicateQuestionIDsDirty = true
    private var automaticQuestionReplies: [String: AutomaticQuestionReply] = [:]
    struct TerminalChoiceTask {
        let token: UUID
        let questionID: String
        let generation: String
        let revision: UInt64
        let task: Task<Void, Never>
    }
    var terminalChoiceTasks: [String: TerminalChoiceTask] = [:]
    var manuallyChangedTerminalChoices: [String: String] = [:]
    private var answeredTerminalChoices: [String: String] = [:]
    private var terminalChoiceFailures: [String: (menu: String, count: Int)] = [:]
    private var heldTerminalInputs: [String: (generation: String, recheck: ContinuousClock.Instant)] = [:]
    private static let maxUnsentAttempts = 5
    private var questionAutomationStopped = false
    private struct AutomaticQuestionReply {
        var token: UUID
        var sessionID: String
        var question: QueuedQuestion
        var answer: String
        var sending = false
        var deadline: Date
        var task: Task<Void, Never>
    }
    var sessions: [String: AgentSession] = [:]
    var sessionOrder: [String] = []
    var inboxes: [String: SessionInbox] = [:]
    private var noticeKeyCache: SessionNotice.KeyCache?
    var records: [ProcessRecord] = []
    private var foregroundCodexSessions = Set<String>()
    var server: SocketServer?
    var pollTask: Task<Void, Never>?
    private var historyPollTask: Task<Void, Never>?
    private var terminalDirectoryTask: Task<Void, Never>?
    private var nextTerminalDirectoryRead: TimeInterval = 0
    private var screenPollTasks: [ScreenHost: Task<Void, Never>] = [:]
    private let monitoring = MonitoringActivity()
    package var sessionMonitoringActivity: NSObjectProtocol? { monitoring.token }
    var monitoringDiagnostics: JSONObject {
        var result = monitoring.diagnostics
        result["codexStatus"] = codexStatusObserver.diagnostics
        result["codexApprovalDaemon"] = codexApprovalDaemon.diagnostics
        return result
    }
    private var requestedScreenRefresh: [ScreenHost: Set<String>] = [:]
    private var approvalScreenRequestedAt: [String: Date] = [:]
    var unchangedScreenReads: [ScreenHost: Int] = [:]
    // Each session keeps its own monitor cadence. One question screen must not
    // make every other tab of the same host read at the question cadence:
    // every Terminal read is an Apple Event that Terminal checks with tccd.
    private var screenReadAt: [String: TimeInterval] = [:]
    private var unchangedSessionReads: [String: Int] = [:]
    private var screenReadSucceeded: Set<String> = []
    private var lastConfirmedScreenRead: [String:TimeInterval] = [:]
    var observationEpoch: UInt64 = 0
    private let historyPollSignal = RemoteTerminalChangeSignal()
    private let screenPollSignals = Dictionary(uniqueKeysWithValues: ScreenHost.allCases.map { ($0, RemoteTerminalChangeSignal()) })
    private var gitBranchTask: Task<Void, Never>?
    private var gitBranchTargets: [String: String] = [:]
    private var gitBranchRefreshUptime: TimeInterval = 0
    var peers: [String: SocketConnection] = [:]
    private struct BridgeProcess: Equatable { let pid: Int32; let tty: String }
    private var bridgeAncestryRecords: [ProcessRecord] = []
    private var bridgeAncestrySessions: [String: BridgeProcess] = [:]
    private var bridgeAncestors: [String: Set<Int32>] = [:]
    private struct BridgeBinding: Equatable {
        let pid: Int32
        let tty: String
        let terminal: TerminalKind
        let peer: String?
        let terminalID: String?
        let title: String?
        let channel: ApprovalChannel
        let phase: SessionPhase

        init(_ session: AgentSession) {
            pid = session.pid
            tty = session.tty
            terminal = session.terminal
            peer = session.bridgeID
            terminalID = session.terminalID
            title = session.terminalTitle
            channel = session.channel
            phase = session.phase
        }
    }
    var bridges: [String: [JSONObject]] = [:] {
        didSet { lastDiscoveryBridgeBindings = nil }
    }
    private var lastDiscoveryBridgeBindings: [String: BridgeBinding]?
    var screens: [String: ScreenState] = [:]
    private var activityTrackers: [String: ActivityTracker] = [:]
    var codexProgressTrackers:[String:CodexProgressTracker]=[:]
    var codexProgressHistory:[String:(token:String,at:Date)]=[:]
    var codexProgressJobs:[String:UUID]=[:]
    public var codexProgressTimeout:TimeInterval=CodexProgressRecovery.timeout
    public var codexProgressWaitSeconds:TimeInterval=20
    /// Only immutable parsing results are reused. Policies, reservations and delivery checks stay live.
    private var screenAnalyses: [String: (raw: String, analysis: ScreenAnalysis)] = [:]
    private var screenAnalysisCacheBytes = 0
    private let screenAnalysisCacheScreenLimit = 512 * 1_024
    private let screenAnalysisCacheTotalLimit = 8 * 1_024 * 1_024
    private var screenPublicationDepth = 0
    private var screenPublicationPending = false
    var screenObservedAt: [String: Date] = [:]
    var handledHookIDs: Set<String> = []
    var hookIDOrder: [String] = []
    var pendingActions: [String: (sessionID: String, event: AuditEvent, peerID: String, dispatchID: UUID, generation: String, requestIdentity: String)] = [:]
    struct ScreenConnection {
        var connectID: UUID?
        var enabled = false
        var permissionBlocked = false
        var retryAfter = Date.distantPast
        var lastIPCReadDelay: Date?
        var admissionMisses = 0
        var batchSize = RemoteTerminalPolling.BatchSize()
    }
    private struct HostScreenRead {
        let started = ProcessInfo.processInfo.systemUptime
        let connectionID: UUID?
        let selectedOnly: Bool
        let monitoring: Bool
        let targets: [String: ScreenTarget]
        let epochs: [String: UInt64]
        let task: Task<Bool?, Never>
    }
    private var hostScreenReads: [ScreenHost: HostScreenRead] = [:]
    var screenConnections: [ScreenHost: ScreenConnection] = [:]
    let screenAdapters: [ScreenHost: ScreenHostAdapter]
    var terminalHistoryStore:TerminalHistoryStore?
    private let terminalProfileLayoutReader:@Sendable ([String]) async throws -> [TerminalProfileTabSnapshot]
    /// A brief cancellation window for supported yes/no confirmations. Ordinary
    /// permission screens are handled immediately; unsafe system changes deny.
    public var automaticConfirmationDelay: TimeInterval = 0.5
    var confirmationDelay: TimeInterval {
        automaticConfirmationDelay.isFinite ? min(30, max(0, automaticConfirmationDelay)) : 0.5
    }
    /// Seconds before each automatic continue; repeated capacity failures reuse the final delay.
    public var capacityResumeDelays: [TimeInterval] = [30, 60, 120, 240, 480]
    /// Transient connection failures continue with a bounded delay until progress or cancellation.
    public var interruptionResumeDelays: [TimeInterval] = [1, 15, 30, 60, 120, 300]
    /// Authentication/configuration fixes may happen outside the CLI. Keep checking slowly.
    public var accountErrorResumeDelays: [TimeInterval] = [60, 120, 300, 600]
    /// A blocked Goal rechecks external conditions at a slower cadence than a network error.
    public var goalBlockedResumeDelays: [TimeInterval] = [30, 60, 120, 300]
    /// Wait after a final check that typed nothing, before trying the next fresh frame.
    public var capacityUnsentRetryDelay: TimeInterval = 3
    /// A continued turn that keeps working this long made progress: its next stop starts a new run.
    public var capacityProgressWindow: TimeInterval = 120
    struct CapacityState {
        enum Phase { case waiting, sending, sent, unavailable, review, cancelled }
        var phase: Phase
        var stop: CodexCapacityStop
        var channel: ApprovalChannel
        var attempt: Int
        var deadline: Date
        var observedAt: Date
        var scheduledID: UUID?
        var dispatchID: UUID?
        var sentAt: Date?
        var unsent = 0
        var workingObserved = false
        var turnIdentity: String?
        var submitOnly = false
    }
    var capacityStates: [String: CapacityState] = [:]
    private var projectedCapacityResumeIDs = Set<String>()
    private var legacyResumeDraftReceipts: [String: [CodexCapacityStop]] = [:]
    private var exitRecoveries: [String: SessionExitRecovery] = [:]
    // Capture once per original process, off the main actor. Completed tasks also
    // cache failed reads, so ordinary screen polling cannot repeatedly probe it.
    private var exitLaunchReads: [String: Task<CodexSessionLaunch?,Never>] = [:]
#if DEBUG
    func observedExitLaunch(_ id:String) async ->CodexSessionLaunch? {await exitLaunchReads[id]?.value}
#endif
    private var exitRecoveryTasks: [String: SessionExitRecovery.Attempt] = [:]
    private var conversationReads = Set<String>()
    /// Retained for source compatibility. Enabled keep-awake now lasts for the app lifetime.
    public var keepAwakeGrace: TimeInterval = 120
    /// On battery at or below this percent the hold ends; macOS's own low-battery sleep is off while it holds.
    public var keepAwakeBatteryFloor = 20
    /// After a failed change to macOS sleep, wait this long before the next try.
    public var keepAwakeRetryDelay: TimeInterval = 60
    /// After heat ends a hold, the Mac must stay cool this long before it holds again, so a Mac near the limit
    /// doesn't flip it every few seconds.
    public var keepAwakeCoolDown: TimeInterval = 300
    private var keepAwakeCoolUntil: Date?
    /// Keep-awake checks read the time here; tests move it by hand.
    public var keepAwakeClock: @MainActor () -> Date = { Date() }
    private let powerControl: PowerControl
    private let keepAwakeSwitch: KeepAwakeSwitch
    private var keepAwakeEnabled = false
    /// nil: not checked since the last failure, which needs `sudo -n -l`.
    private var keepAwakeRule: Bool?
    private var keepAwakeRetryAfter = Date.distantPast
    private var keepAwakeFailure: String?
    private var keepAwakeEvaluating = false
    private var keepAwakeAgain = false
    private var keepAwakeWaiters: [CheckedContinuation<Void, Never>] = []
    /// Set by `stop()`: a check that resumes afterwards changes nothing.
    private var keepAwakeStopped = false
    private var keepAwakeTask: Task<Void, Never>?
    private let keepAwakeSignal = RemoteTerminalChangeSignal()
    private var keepAwakeActivity: NSObjectProtocol?
    private let mouseActivity: MouseActivity
    private var mouseActivityTask: Task<Void, Never>?
    var discoveryTask: Task<Void, Never>?
    @Published public internal(set) var codexAccountTransitionEnabled = false
    @Published public internal(set) var codexAccountTransitionStates: [String: CodexAccountTransitionState] = [:]
    @Published public internal(set) var codexAccountTransitionBusy = false
    @Published public internal(set) var codexAccountTransitionNotice: String?
    public var codexAccountTransitionHeld: Bool { codexAccountTransitionStates.values.contains(where: \.held) }
    let codexAccountTransitionServices: CodexAccountTransitionServices
    let diagnosticServerReads = CodexServerStatusReads()
    let codexManagedServerServices:CodexManagedServerServices
    let codexAccountInspectionServices:CodexAccountInspectionServices
    var codexAccountInspectionTasks:[String:(id:UUID,task:Task<CodexAccountInspection,Error>)]=[:]
    var codexAccountInspectionEpochs:[String:UUID]=[:]
    @Published public internal(set) var codexSessionAttachmentNotice:String?
    private var restoredCodexHomesPending = true
    var codexSessionAttachments:[String:CodexSessionAttachment]=[:] { didSet { codexHoldRevision &+= 1 } }
    var codexAttachmentWaitReasons:[String:String]=[:]
    var codexAttachmentToolHostGrants:[String:[String:[ProcessRecord]]]=[:]
    var codexAttachmentHomes:Set<String>=[]
    private var codexNativeAttachmentTask:Task<Void,Never>?
    var codexNativeAttachmentPending: [String: String] = [:]
    private var pendingBrowserLogin: UUID?
    var codexNativeAttachmentFailures:Set<String>=[]
    var codexAttachmentActiveIDs:Set<String>=[] { didSet { if oldValue != codexAttachmentActiveIDs { codexHoldRevision &+= 1 } } }
    var codexManagedServerAutomaticTask:Task<Void,Never>? {
        didSet { monitoring.set(.managedServer, active: codexManagedServerAutomaticTask != nil) }
    }
    var codexManagedServerAutomaticHomes:Set<String>=[]
    var codexManagedServerStartTask:Task<CodexManagedServerStatus,Error>?
    let usesLiveDiagnosticTargets: Bool
    let codexAccountTargetReader: @Sendable ([ProcessRecord]) async throws -> [CodexAccountTransitionTarget]
    let codexAccountProcessReader: @Sendable () throws -> [ProcessRecord]
    var codexAccountCoordinators: [String: CodexAccountTransitionCoordinator] = [:]
    var codexMigrationCoordinator:CodexSessionMigrationCoordinator?
    var codexMigrationHeldClients:Set<CodexMigrationClientID>=[] { didSet { if oldValue != codexMigrationHeldClients { codexHoldRevision &+= 1 } } }
    var codexMigrationRecoveryError:String? { didSet { if oldValue != codexMigrationRecoveryError { codexHoldRevision &+= 1 } } }
    var codexMigrationReconnectContexts:[String:SessionExitRecovery]=[:] { didSet { codexHoldRevision &+= 1 } }
    private var codexMigrationReconnectRecoveryError:String? { didSet { if oldValue != codexMigrationReconnectRecoveryError { codexHoldRevision &+= 1 } } }
    var codexMigrationRunningIDs:Set<String>=[]
    var codexAccountObservedTargets: [CodexAccountTransitionTarget] = [] { didSet { if oldValue != codexAccountObservedTargets { codexHoldRevision &+= 1 } } }
    private var membershipExpiryTask: Task<Void, Never>?
    var codexAccountMembershipVerifiedAt: Date? {
        didSet {
            if oldValue.map({ Date().timeIntervalSince($0) < 8 }) != codexAccountMembershipVerifiedAt.map({ Date().timeIntervalSince($0) < 8 }) {
                codexHoldRevision &+= 1
            }
            membershipExpiryTask?.cancel()
            guard let stamp = codexAccountMembershipVerifiedAt, codexAccountTransitionHeld else { return }
            membershipExpiryTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, stamp.addingTimeInterval(8).timeIntervalSinceNow))) }
                catch { return }
                guard let self, self.codexAccountMembershipVerifiedAt == stamp, self.codexAccountTransitionHeld else { return }
                self.codexHoldRevision &+= 1
            }
        }
    }
    private var codexAccountMembershipRefreshTask:Task<Void,Never>?
    var codexAccountTransitionTask: Task<Void, Never>?
    var codexAccountCheckTask:Task<Void,Never>?
    var recentlyChangedCodexHomes: Set<String> = []
    var codexAccountNativeWakePending=false
    let codexAccountTransitionSignal=RemoteTerminalChangeSignal()
    var codexAccountTransitionEpoch = UUID()
    static let codexAccountJournalKey = "codexAccountTransitions.v1"
    static let codexAccountLoginRequestsKey = "codexAccountLoginRequests.v1"
    var codexAccountLoginRequests: [String:String] = [:]
    var lastRecordedNativeCodexLoginID: String?
    func codexAccountInputHeld(_ id: String) -> Bool {
        if cohortHeldSessionIDs.contains(id){return true}
        guard let session=sessions[id],session.agent == .codex else{return false}
        return codexMigrationRecoveryError != nil || codexMigrationReconnectRecoveryError != nil
            || codexMigrationReconnectContexts.values.contains(where:{$0.session.tty==session.tty})
            || codexMigrationHeldClients.contains(.init(pid:session.pid,started:session.started,tty:session.tty))
            || codexAccountTransitionInputHeld(session) || codexAttachmentActiveIDs.contains(id) || codexSessionAttachments.values.contains {
            [.needsPause,.pauseReserved,.waitingPause,.needsTab,.tabReserved,.exitReserved,.waitingShell,.launchReserved,.verifying].contains($0.phase) && ($0.context.session.tty==session.tty || ($0.replacesTab && "/dev/"+$0.context.shell.tty==session.tty))
        }
    }
    /// The native session view uses the same barrier as the input transports,
    /// including clients whose server membership is not yet verified.
    public func codexApprovalHoldReason(sessionID:String)->String? {
        guard let session=sessions[sessionID],session.phase != .ended,codexAccountInputHeld(sessionID) else{return nil}
        if let error=codexMigrationRecoveryError ?? codexMigrationReconnectRecoveryError {
            return "로그인 그룹 이동 기록을 확인하지 못해 자동 입력을 보류합니다. "+error
        }
        if codexMigrationHeldClients.contains(.init(pid:session.pid,started:session.started,tty:session.tty)) {
            return "로그인 그룹 이동 준비·실행 중입니다. 이동을 완료하거나 실행 전 준비를 취소하면 자동 승인을 다시 확인합니다."
        }
        return "계정 전환·세션 연결을 확인하는 동안 자동 승인을 보류합니다. 계정·로그인에서 진행 상태를 확인하거나 남은 전환을 중지해주세요."
    }
    func codexAccountTransitionInputHeld(_ session:AgentSession,home:String?=nil)->Bool {
        let held=codexAccountTransitionStates.filter {key,state in state.held && (home==nil || home==key)}
        guard !held.isEmpty else{return false}
        func matches(_ witness:CodexAccountTransitionWitness)->Bool {
            witness.pid==session.pid && witness.started==session.started && witness.tty==session.tty
        }
        // Retain the original barrier even while its socket disappears during
        // restart. PID alone cannot authorize a reused process or terminal.
        if held.values.contains(where:{$0.witnesses.contains(where:matches)}) {return true}
        guard codexAccountMembershipFresh else{return true}
        let homes=Set(codexAccountObservedTargets.filter{$0.witnesses.contains(where:matches)}.map(\.home))
        // Release unrelated inputs only with positive, unambiguous evidence of
        // a different server. Unknown clients retain the conservative barrier.
        guard homes.count==1,let connected=homes.first else{return true}
        return held[connected] != nil
    }
    private var codexAccountMembershipFresh:Bool {
        guard let checked=codexAccountMembershipVerifiedAt else{return false}
        let age=Date().timeIntervalSince(checked)
        return age>=0 && age<8
    }
    func updateCodexAccountMembership(_ targets:[CodexAccountTransitionTarget]) throws {
        guard Set(targets.map(\.home)).count==targets.count else {throw AppError.message("같은 Codex 홈의 연결이 중복되어 전환을 보류했습니다.")}
        codexAccountObservedTargets=targets;codexAccountMembershipVerifiedAt=Date()
        if codexAccountTransitionHeld {startCodexAccountMembershipRefresh()}
    }
    func startCodexAccountMembershipRefresh() {
        guard codexAccountMembershipRefreshTask==nil,!remoteInputStopped else{return}
        let epoch=codexAccountTransitionEpoch
        codexAccountMembershipRefreshTask=Task { [weak self] in
            // A daemon restart can await its graceful drain for several minutes.
            // Membership has its own read-only loop, independent of that wait.
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(2))} catch {break}
                guard let self,epoch==self.codexAccountTransitionEpoch,!self.remoteInputStopped,self.codexAccountTransitionHeld else{break}
                do {
                    let reader=self.processReader
                    let records=try await Task.detached(priority:.utility){try reader()}.value
                    let targets=try await self.codexAccountTargetReader(records)
                    guard !Task.isCancelled,epoch==self.codexAccountTransitionEpoch else{break}
                    let changed=targets != self.codexAccountObservedTargets || !self.codexAccountMembershipFresh
                    try self.updateCodexAccountMembership(targets)
                    if changed {self.publish()}
                } catch {
                    guard !Task.isCancelled,epoch==self.codexAccountTransitionEpoch else{break}
                    self.codexAccountObservedTargets=[];self.codexAccountMembershipVerifiedAt=nil
                    self.publish()
                }
            }
            if let self,epoch==self.codexAccountTransitionEpoch {self.codexAccountMembershipRefreshTask=nil}
        }
    }
    static let codexAccountHoldMessage = "계정 전환을 위해 Codex 작업을 중단·대기하고 있습니다. 전환 결과를 확인한 뒤 입력해주세요."
    var revision: UInt64 = 0
    struct ScreenState {
        var raw: String
        var prompt: ApprovalPrompt
        var attempted = false
        var generation: String
        var isCurrent = true
        var scheduledID: UUID?
        var validationFailures = 0
        var dispatchDeferrals = 0
        var hasDeliveryHistory: Bool { attempted || validationFailures > 0 || dispatchDeferrals > 0 }
        var transientRetryCount = 0
        var retryAfter: Date?
        var dispatchID: UUID?
        var workFocusCheck: UUID?
        var reviewDetail: String?
        var autoApproveItemID: String?
    }

    public init(paths: AppPaths = AppPaths(), terminalReader: (@Sendable ([String]) throws -> TerminalSnapshot)? = nil, questionTransport: CodexReplyTransport = .live, claudeRegistryReader: @escaping @Sendable ([ProcessRecord]) -> [ClaudeSessionRegistration] = { ClaudeSessionRegistry.read(records: $0) }, processReader: (@Sendable () throws -> [ProcessRecord])? = nil, screenAdapters: [ScreenHost: ScreenHostAdapter] = [:], powerControl: PowerControl = .live, managedPTY: ManagedPTYManager = ManagedPTYManager(), terminalWindowCapture: TerminalWindowCapture? = nil, itermWindowCapture: TerminalWindowCapture? = nil, orcaSnapshotReader: (@Sendable (String) async throws -> OrcaTerminalSnapshot)? = nil, requestTerminalKeyboardPermission: (@MainActor @Sendable () -> Void)? = nil, bridgeOwnerBundle: (@MainActor @Sendable (Int32) -> String?)? = nil, terminalInputAvailable: (@Sendable () -> Bool)? = nil,
                terminalInputIdentity: (@Sendable (Int32) -> TTYInputIdentity?)? = nil, testScreenSharing: TestScreenSharing? = nil,
                codexQueue: CodexQueueTransport = .live, mouseActivityControl: MouseActivityControl = .live,
                codexGroupReader: (@Sendable (ProcessRecord) throws -> CodexThreadLocation?)? = nil,
                codexGroupEnvironment: (@Sendable (ProcessRecord) -> [String: String]?)? = nil,
                groupModelSettingsReader: (@Sendable (SessionGroupLiveSession) -> SessionGroupModelSettings?)? = nil,
                profileExecutionSettingsReader: (@Sendable (SessionGroupLiveSession) -> TerminalProfileExecutionSettings?)? = nil,
                groupClaudeCompletionReader: (@Sendable (SessionGroupLiveSession, Date, String) -> WorkCompletion?)? = nil,
                webLoopbackOnly: Bool = false, isolateByDefault: Bool = false, singleProcessReader: (@Sendable (Int32) throws -> [ProcessRecord])? = nil,cloudflareServices:CloudflareServices = .live,
                workersServices:CloudflareWorkersServices = .live,relayServices:CloudflareRelayServices = .live,nativeKeyboardActivity:NativeKeyboardActivity? = nil,publishedUpdateServices:PublishedUpdateServices = .live,
                terminalProfileLayoutReader:(@Sendable ([String]) throws -> [TerminalProfileTabSnapshot])? = nil,
                osPermissionServices:OSPermissionServices? = nil,codexGoals:CodexGoalTransport = .live,codexConversation:CodexConversationTransport = .live,
                codexSubagentGoals:CodexSubagentGoalServices = .live,
                codexAccountTransitions:CodexAccountTransitionServices? = nil,
                codexAccountTargets:(@Sendable ([ProcessRecord]) async throws -> [CodexAccountTransitionTarget])? = nil,
                codexManagedServers:CodexManagedServerServices = .live,diagnosticServices:CodexDiagnosticServices = .live,
                codexAccountInspections:CodexAccountInspectionServices?=nil) throws {
        self.codexDiagnostics=CodexDiagnostics(services:diagnosticServices)
        usesLiveDiagnosticTargets = codexAccountTargets == nil && processReader == nil
        if let codexGroupEnvironment { self.diagnosticEnvironment = codexGroupEnvironment }
        else if processReader==nil {self.diagnosticEnvironment={ProcessEnvironment.read($0)}}
        else {self.diagnosticEnvironment={_ in nil}}
        self.codexManagedServerServices=codexManagedServers
        self.codexAccountInspectionServices=codexAccountInspections ?? (processReader==nil ? .live:.inactive)
        self.codexAccountTransitionServices = codexAccountTransitions ?? .live
        let accountTargetReader:@Sendable([ProcessRecord]) async throws -> [CodexAccountTransitionTarget]
        if let codexAccountTargets {accountTargetReader=codexAccountTargets}
        else if processReader==nil {accountTargetReader={try await CodexAccountTransitionTarget.discover($0)}}
        else {accountTargetReader={_ in []}}
        self.codexAccountTargetReader={records in
            var targets=try await accountTargetReader(records)
            for index in targets.indices {targets[index].home=try CodexAccountTransitionTarget.canonicalHome(targets[index].home)}
            return targets
        }
        self.codexConversation=codexConversation
        self.paths = paths
        self.osPermissionServices=osPermissionServices ?? (processReader == nil ? OSPermissionAutomation.live:.inactive)
        self.osPermissionMonitoringEnabled=processReader==nil || osPermissionServices != nil
        self.publishedUpdateServices=publishedUpdateServices
        if let terminalProfileLayoutReader {
            self.terminalProfileLayoutReader={ ttys in
                try await Task.detached(priority:.utility) {try terminalProfileLayoutReader(ttys)}.value
            }
        }
        else if processReader == nil {self.terminalProfileLayoutReader={try await TerminalProfileTopology.readForProfile(ttys:$0)}}
        else {self.terminalProfileLayoutReader={_ in []}}
        // Synthetic/injected process inventories have no implicit association
        // with the user's desktop. Tests can supply explicit keyboard activity.
        self.nativeKeyboardActivity = nativeKeyboardActivity ?? (processReader == nil ? .live:.inactive)
        self.cloudflareServices=cloudflareServices
        self.workersServices=workersServices;self.relayServices=relayServices
        self.launchLoopbackOnly = webLoopbackOnly
        self.testScreens = testScreenSharing ?? TestScreenSharing()
        let inventorySignal = remoteInventoryChanges
        self.testScreens.onInventoryChange = { inventorySignal.notify() }
        webQuestions.onInventoryChange = { inventorySignal.notify() }
        self.managedPTY = managedPTY
        self.powerControl = powerControl
        mouseActivity = MouseActivity(control: mouseActivityControl)
        keepAwakeSwitch = KeepAwakeSwitch(control: powerControl, marker: paths.directory.appendingPathComponent("keep-awake.hold").path)
        var adapters = Dictionary(uniqueKeysWithValues: ScreenHost.allCases.map { ($0, ScreenHostAdapter.live($0, terminalReader:terminalReader)) })
        adapters[.pty] = managedPTY.adapter
        adapters[.tmux] = tmuxRelay.adapter
        if processReader != nil,screenAdapters[.terminal]==nil {adapters[.terminal]?.history=nil}
        self.screenAdapters = adapters.merging(screenAdapters) { _, explicit in explicit }
        self.questionTransport = questionTransport
        self.codexQueue = codexQueue
        self.codexGoals = codexGoals
        self.codexSubagentGoals = codexSubagentGoals
        self.claudeRegistryReader = claudeRegistryReader
        self.processReader = processReader ?? { try ProcessDiscovery.read() }
        self.codexGroupReader = codexGroupReader ?? { record in
            try CodexThreadLocation.locateLive(record)
        }
        self.codexGroupEnvironment = codexGroupEnvironment ?? { ProcessEnvironment.read($0) }
        let modelReader = SessionGroupModelSettingsReader()
        self.groupTranscriptReader = modelReader
        if let groupModelSettingsReader {
            self.groupModelSettingsReader = { targets in
                var result: [String: SessionGroupModelSettings] = [:]
                for live in targets where live.conversationID.flatMap(UUID.init(uuidString:)) != nil && !live.providerIdentityAmbiguous {
                    result[live.id] = groupModelSettingsReader(live)
                }
                return result
            }
        } else { self.groupModelSettingsReader = { modelReader.readAll($0) } }
        self.profileExecutionSettingsReader = profileExecutionSettingsReader ?? (processReader == nil ? { TerminalProfileExecutionSettingsReader.read($0) } : { _ in nil })
        self.groupClaudeCompletionReader = groupClaudeCompletionReader ?? { modelReader.completion($0, after: $1, task: $2) }
        if let processReader { self.terminalProcessReader = { _, _ in try processReader() } }
        else { self.terminalProcessReader = { try ProcessDiscovery.terminalRecords(tty: $0, including: $1) } }
        self.usesNativeGroupProcessReader = processReader == nil && singleProcessReader == nil
        if let processReader { self.groupProcessReader = { _ in try processReader() } }
        else { self.groupProcessReader = { try ProcessDiscovery.sessionRecords(for: $0) } }
        if let singleProcessReader { self.singleProcessReader = singleProcessReader }
        else if let processReader { self.singleProcessReader = { _ in try processReader() } }
        else { self.singleProcessReader = { try ProcessDiscovery.read(pid: $0) } }
        self.discoveryReader = processReader ?? { try ProcessDiscovery.readSessions() }
        self.codexAccountProcessReader = codexAccountTargets == nil ? self.discoveryReader : self.processReader
        self.remoteProcessVerifier = { session in
            // A first screen already exists in the monitor. Verify its live
            // owner without launching a second process on the handshake path.
            // Custom readers and unsupported/background cases retain ps checks.
            if processReader == nil, let before = try? TTYInputIdentity.capture(pid:session.pid),
               TmuxRelay.currentProcess(pid:session.pid,started:session.started,tty:session.tty,agent:session.agent) != nil {
                guard let after = try? TTYInputIdentity.capture(pid:session.pid), before.sameProcess(as:after) else { return false }
                return true
            }
            let records = try processReader.map { try $0() } ?? ProcessDiscovery.read(pid: session.pid)
            return records.contains {
                $0.pid == session.pid && $0.started == session.started && $0.agent == session.agent && "/dev/" + $0.tty == session.tty
            }
        }
        self.requestTerminalKeyboardPermission = requestTerminalKeyboardPermission ?? { _ = TerminalKeyboard.requestPermission() }
        self.terminalInputAvailable = terminalInputAvailable ?? { TerminalInputClient.shared.isAvailable }
        self.terminalInputIdentity = terminalInputIdentity ?? { try? TTYInputIdentity.capture(pid: $0) }
        self.bridgeOwnerBundle = bridgeOwnerBundle ?? { VSCodeWindowAdapter.ownerBundleID(ownerPID: $0) }
        // Explicit emulator adapters in fixtures do not inspect real native windows.
        if let terminalWindowCapture { nativeWindowCaptures[.terminal] = terminalWindowCapture }
        else if screenAdapters[.terminal] == nil { nativeWindowCaptures[.terminal] = TerminalWindowCapture() }
        if let itermWindowCapture { nativeWindowCaptures[.iterm] = itermWindowCapture }
        else if screenAdapters[.iterm] == nil { nativeWindowCaptures[.iterm] = TerminalWindowCapture(host: .iterm) }
        if let orcaSnapshotReader { self.orcaSnapshotReader = orcaSnapshotReader }
        else if screenAdapters[.orca] == nil {
            let source = OrcaTerminalStream()
            self.orcaSnapshotReader = { try await source.snapshot(handle: $0) }
        } else { self.orcaSnapshotReader = nil }
        try paths.prepare()
        store = try AuditStore(engineDatabasePath: paths.database)
        if let saved = store.value(CodexSessionDirectory.key),
           let entries = try? JSONDecoder().decode([String: CodexSessionDirectory].self, from: Data(saved.utf8)) {
            codexDirectories = entries
        }
        if let saved = store.value("childApprovalReceipts") {
            childApprovalReceipts = try JSONDecoder().decode([String: CodexChildApprovalNavigation.Receipt].self, from: Data(saved.utf8))
        }
        if let saved = store.value("claudeParents"), let parents = try? JSONDecoder().decode([String: String].self, from: Data(saved.utf8)) {
            claudeParents = parents
        }
        if let saved = store.value("sessionOrder"),
           let ids = try? JSONDecoder().decode([String].self, from: Data(saved.utf8)) {
            var seen = Set<String>()
            sessionOrder = ids.filter { seen.insert($0).inserted }
        }
        snapshot = EngineSnapshot(sessions: [], events: store.recent(), paused: store.value("paused") == "true", health: ConnectionHealth())
        if store.value("networkIsolation") == nil, isolateByDefault,
           store.value("webEnabled") == nil, store.value("webNodeID") == nil {
            // A fresh install starts closed. Existing installs keep their saved LAN setup.
            try? store.set("networkIsolation", "true")
        }
        networkIsolated = store.value("networkIsolation") == "true"
        lanUpdate = Self.idleLANUpdate(enabled: store.value("lanUpdateEnabled") != "false" && !networkIsolated, isolated: networkIsolated)
        snapshot.questionNotificationDelaySeconds = store.value("questionNotificationDelaySeconds").flatMap(Int.init)
        snapshot.codexProgressRecoveryEnabled=store.value("codexProgressRecoveryEnabled") != "false"
        codexAccountTransitionEnabled = store.value("codexAccountTransitionEnabled") == "true"
        if let saved=store.value(Self.codexAccountLoginRequestsKey),let requests=try? JSONDecoder().decode([String:String].self,from:Data(saved.utf8)) {
            var grouped:[String:Set<String>]=[:]
            for (home,id) in requests where UUID(uuidString:id) != nil {
                if let key=try? CodexAccountTransitionTarget.canonicalHome(home) {grouped[key,default:[]].insert(id)}
            }
            // Conflicting aliases do not authorize replay. A fresh explicit
            // login/reconnect replaces them with one canonical receipt.
            codexAccountLoginRequests=grouped.compactMapValues{$0.count==1 ? $0.first:nil}
        }
        if let journal = store.value(Self.codexAccountJournalKey),
           let restored = try? JSONDecoder().decode([String: CodexAccountTransitionState].self, from: Data(journal.utf8)) {
            codexAccountTransitionStates = restored.mapValues { state in
                var copy = state
                if copy.held { copy.phase = .review; copy.detail = "이전 전환 결과를 확인해주세요. 중단·서버 전환 명령을 반복하지 않았습니다." }
                return copy
            }
        }
        keepAwakeEnabled = store.value("keepAwake") == "true"
        mouseActivity.setEnabled(store.value("mouseActivity") == "true")
        snapshot.mouseActivity = mouseActivity.status
        snapshot.keepAwake = keepAwakeEnabled ? KeepAwakeStatus(phase: .checking, detail: Self.keepAwakeChecking, enabled: true, ruleFile: powerControl.ruleFile())
            : KeepAwakeStatus(phase: .off, detail: Self.keepAwakeOff, enabled: false, ruleFile: powerControl.ruleFile())
        let hooksInstalled = HookInstaller.isInstalled()
        monitoring.set(.hookListener, active: hooksInstalled)
        snapshot.health.claude = hooksInstalled ? "설치됨 · 세션 이벤트 대기" : "훅 설치 필요"
        // Restore only a connection the user explicitly enabled from the app.
        for host in ScreenHost.allCases {
            let enabled = host == .pty || (host == .tmux ? store.value(Self.enabledKey(host)) != "false" : store.value(Self.enabledKey(host)) == "true")
            screenConnections[host] = ScreenConnection(enabled: enabled)
            var health = snapshot.health.screen(host)
            health.requested = enabled
            if enabled { health.status = "저장된 \(host.title) 연결 복원 중…" }
            snapshot.health.setScreen(host, health)
        }
        if let saved = store.value("interruptedSessions"),
           let values = try? JSONDecoder().decode([SessionExitRecovery].self,from:Data(saved.utf8)) {
            for var value in values.suffix(100) where value.session.interruption?.needsAttention == true &&
                Date().timeIntervalSince(value.session.interruption?.date ?? .distantPast) < 7 * 86400 {
                if value.state == .launching { value.transition(to: .review, detail: "이전 복구 입력의 결과를 확인해주세요.") }
                restoreNotificationReceipts(&value.session)
                value.session.phase = .ended; value.session.channel = .none; value.session.automatic = false
                sessions[value.session.id] = value.session; exitRecoveries[value.session.id] = value
            }
        }
        if let saved = store.value("interruptedSessionNotices"),
           let values = try? JSONDecoder().decode([AgentSession].self,from:Data(saved.utf8)) {
            for var value in values.suffix(100) where sessions[value.id] == nil && value.interruption?.needsAttention == true &&
                Date().timeIntervalSince(value.interruption?.date ?? .distantPast) < 7 * 86400 {
                restoreNotificationReceipts(&value)
                sessions[value.id] = value
            }
        }
        configureNativeCodexLogin()
        if let saved=store.value("codexSessionAttachments"),let data=saved.data(using:.utf8),let states=try? JSONDecoder().decode([String:CodexSessionAttachment].self,from:data) {codexSessionAttachments=states.mapValues {var restored=$0;restored.authorizedToolHosts=nil;return restored}}
        if let saved=store.value("codexNativeAttachmentFailures.v1"),let data=saved.data(using:.utf8),let homes=try? JSONDecoder().decode([String].self,from:data) {codexNativeAttachmentFailures=Set(homes)}
        refreshCodexMigrationHolds()
        if let saved=store.value("codexMigrationReconnectContexts.v1"),!saved.isEmpty {
            do {codexMigrationReconnectContexts=try JSONDecoder().decode([String:SessionExitRecovery].self,from:Data(saved.utf8))}
            catch {codexMigrationReconnectRecoveryError=error.localizedDescription}
        }
        let hadPreexistingAgyArtifacts = store.value("agyStoreID") != nil ||
            store.value("agyHookGuardsInitialized") != nil ||
            FileManager.default.fileExists(atPath: Self.agyHookGuardCleanSealURL(in: paths.directory).path) ||
            FileManager.default.fileExists(atPath: Self.agyHookGuardFailureMarkerURL(in: paths.directory).path) ||
            FileManager.default.fileExists(atPath: Self.agyHookGuardInitPendingURL(in: paths.directory).path)
        if store.engineDatabaseUsedFallback {
            markAgyExternalConflict("파일 시스템이 원자적 DB 발행을 지원하지 않아 agy 자동 승인을 수동 보류했습니다.")
            syncAgyGlobalHold()
        } else if store.engineOpenedNonWALConverted && hadPreexistingAgyArtifacts {
            markAgyExternalConflict("비-WAL 상태의 agy 데이터베이스가 감지되어 안전을 위해 agy 자동 승인을 수동 보류했습니다.")
            syncAgyGlobalHold()
        } else {
            loadAgyPersistentStateFromStore(allowContentionDeferral: true)
            if agyReceiptStoreCorrupted || agyInitReadWasContended {
                syncAgyGlobalHold()
            } else if !agyHookGuardsInitialized {
                // Establish the initial baseline row and clean seal ONLY while holding `.agy-owner.lock`
                // (`LOCK_SH`) and `.agy-persistence.lock` (`LOCK_EX`) so a second instance in `init` can never
                // touch disk while a primary running instance owns this directory. Never acquire `LOCK_EX` on
                // `.agy-owner.lock` or spawn background tasks during `init()`.
                if !initializeAgyBaselineIfNeeded(preserveInitSentinel: false, allowRetryTask: false) {
                    if !agyInitReadWasContended && !agyPersistenceDirty {
                        markAgyExternalConflict(snapshot.health.agyHoldReason ?? "agy 초기 영속 상태를 생성하지 못했습니다.")
                        _ = attemptDurableAgyInvalidationNow(payload: "init_failed\n")
                    }
                    syncAgyGlobalHold()
                }
            }
        }
    }
    public func startCodexBrowserLogin(_ target: CodexAccountTransitionTarget) async throws {
        let home = try CodexAccountTransitionTarget.canonicalHome(target.home)
        try validateCodexLoginHome(home)
        let request = UUID()
        pendingBrowserLogin = request
        defer { if pendingBrowserLogin == request { pendingBrowserLogin = nil } }
        if let inspection = codexAccountCheckTask { await inspection.value }
        guard pendingBrowserLogin == request else { throw CancellationError() }
        try Task.checkCancellation()
        guard !remoteInputStopped, !agentAccounts.codexLoginActive, !codexAccountTransitionBusy else {
            throw AppError.message(codexAccountControlBlockReason() ?? "현재 로그인 상태를 확인해주세요.")
        }
        try agentAccounts.beginNativeCodexLogin(target)
    }

    private func configureNativeCodexLogin() {
        codexNativeAttachmentTask?.cancel();codexNativeAttachmentTask=nil;codexNativeAttachmentPending.removeAll()
        let accounts=agentAccounts
        accounts.nativeCodexLoginWillStart={ [weak self,weak accounts] target in
            guard let self,let accounts,self.agentAccounts===accounts,!self.remoteInputStopped,!self.codexAccountTransitionBusy else {throw AppError.message("진행 중인 계정 확인·전환이 끝난 뒤 로그인해주세요.")}
            let home = try CodexAccountTransitionTarget.canonicalHome(target.home)
            if let state = self.codexAccountTransitionStates[home], state.held && !state.waitingBeforeRestart {
                throw AppError.message(state.detail)
            }
            try self.validateCodexLoginHome(target.home)
        }
        accounts.nativeCodexLoginDidStart={ [weak self,weak accounts] home in
            guard let self,let accounts,self.agentAccounts===accounts,!self.remoteInputStopped else{return}
            self.invalidateCodexAccountInspection(home:home)
        }
        accounts.nativeCodexLoginDidEnd={ [weak self,weak accounts] home in
            guard let self,let accounts,self.agentAccounts===accounts,!self.remoteInputStopped else{return}
            self.invalidateCodexAccountInspection(home:home)
        }
        accounts.nativeCodexLoginCompleted={ [weak self,weak accounts] home in
            guard let self,let accounts,self.agentAccounts === accounts,!self.remoteInputStopped else{return}
            let epoch=self.codexAccountTransitionEpoch
            let loginID=accounts.nativeCodexLogin?.id ?? UUID().uuidString
            self.codexNativeAttachmentPending = [home: loginID]
            self.codexNativeAttachmentTask?.cancel()
            self.codexNativeAttachmentTask=Task { [weak self,weak accounts] in
                guard !Task.isCancelled,let self,let accounts,self.agentAccounts === accounts,!self.remoteInputStopped,self.codexAccountTransitionEpoch==epoch else{return}
                do {
                    self.codexAccountNativeWakePending=true
                    defer {if self.agentAccounts===accounts,self.codexAccountTransitionEpoch==epoch, self.codexNativeAttachmentPending[home] == loginID {self.codexNativeAttachmentPending.removeValue(forKey: home);self.codexAccountTransitionSignal.notify()}}
                    try await self.reconnectCodexLogin(home:home,loginRequestID:loginID)
                    self.codexAccountTransitionSignal.notify()
                } catch {
                    guard self.agentAccounts===accounts,!self.remoteInputStopped,self.codexAccountTransitionEpoch==epoch else{return}
                    guard !Task.isCancelled, accounts.nativeCodexLogin?.id == loginID else { return }
                    self.codexNativeAttachmentFailures.insert(home);self.lastRecordedNativeCodexLoginID = loginID
                    try? self.store.set("codexNativeAttachmentFailures.v1",String(decoding:JSONEncoder().encode(Array(self.codexNativeAttachmentFailures).sorted()),as:UTF8.self))
                    self.codexAccountNativeWakePending=false;self.codexAccountTransitionNotice="로그인은 완료됐지만 기존 세션 연결이 보류됐습니다. \(error.localizedDescription)"
                }
            }
        }
    }
    static func connectionGuide(_ session: AgentSession) -> String {
        if session.agent == .agy { return "연결 설정에서 agy 훅을 설치하고 agy 대화를 이어가세요." }
        if let host = ScreenHost(kind: session.terminal) { return "연결 설정에서 \(host.title) 연결 또는 Claude 훅을 설정하세요." }
        switch session.terminal {
        case .vscode: return "VS Code 확장을 연결하세요. 이미 실행 중인 Claude는 훅으로도 연결할 수 있습니다."
        case .unknown where session.hostName != nil:
            return "\(session.hostName!)의 화면은 읽을 수 없습니다. Claude는 훅으로 연결할 수 있습니다."
        default: return "연결 설정에서 Terminal 연결 또는 Claude 훅을 설정하세요."
        }
    }
    private static func enabledKey(_ host: ScreenHost) -> String { host == .terminal ? "terminalEnabled" : "screenHost.\(host.rawValue).enabled" }
    private func updateHealth(_ host: ScreenHost, _ change: (inout ScreenHostHealth) -> Void) {
        var health = snapshot.health.screen(host)
        change(&health)
        if health != snapshot.health.screen(host) { snapshot.health.setScreen(host, health) }
    }

    public func start(poll: Bool = true, webByDefault: Bool = false) throws {
        guard server == nil else { throw AppError.message("AutoApprove가 이미 실행 중입니다.") }
        // Cancel and drain any pre-start persistence task on this instance BEFORE acquiring `.agy-owner.lock`
        // so same-instance pre-start work can never race with `start()`.
        agyPersistenceRunStop.set(true)
        agyPersistenceRetryTask?.cancel(); agyPersistenceRetryTask = nil
        agyInitRecoveryTask?.cancel(); agyInitRecoveryTask = nil
        agyDurableInvalidationTask?.cancel(); agyDurableInvalidationTask = nil
        agyPersistenceWriteLock.withLock {}
        var ownerLockAcquired = false
        switch agyOwnerLock.acquire(in: paths.directory) {
        case .acquired:
            ownerLockAcquired = true
        case .alreadyOwned:
            throw AppError.message("AutoApprove가 이미 실행 중입니다.")
        case .ioError:
            // Lock file itself is unwritable/broken (not held by another running instance):
            // isolate failure to agy (fail-closed) without blocking non-agy app startup.
            agyOwnerLockBroken = true
            agyReceiptStoreCorrupted = true
            agyInitReadWasContended = false
            agyLastOwnActiveToken = nil
            snapshot.health.agyHoldReason = "agy 소유자 잠금 파일을 열지 못해 agy 자동 승인을 수동 보류했습니다."
        }
        var started = false
        var armedRunToken: String?
        var previousOwnerSlotWasClean = false
        defer {
            if !started {
                if let token = armedRunToken, previousOwnerSlotWasClean {
                    _ = agyOwnerLock.markCleanIfActive(in: paths.directory, token: token)
                }
                if armedRunToken != nil {
                    agyOwnerRunToken = nil
                }
                agyOwnerLock.release()
            }
        }
        // Pre-arm `"active:<runToken>\n"` + fsync in `.agy-owner.lock` BEFORE opening the socket so that
        // any later failure (including clonefile CoW ENOSPC, chmod 500, SQLite lock, or SIGKILL) requires
        // ZERO further disk writes to guarantee fail-closed recovery on restart. If arming fails because
        // `.agy-owner.lock` itself is broken, `agyOwnerLockBroken` becomes `true` and refuses all `agyHook`
        // PreToolUse calls (`deny`). If a previous run exited uncleanly while this run acquired `LOCK_EX`
        // cleanly, agy automatic approval stays held (`agyReceiptStoreCorrupted = true`) while hooks still
        // fall back safely to manual `ask` until the user explicitly resets the hold in Connection Settings.
        var startArmFailed = !ownerLockAcquired
        if ownerLockAcquired {
            agyOwnerLockBroken = false
            let slotState = agyOwnerLock.readSlotState(in: paths.directory)
            let slotAcceptable: Bool
            switch slotState {
            case .clean:
                previousOwnerSlotWasClean = true
                slotAcceptable = true
            case .active(let existingToken):
                slotAcceptable = (existingToken == agyLastOwnActiveToken && agyPersistenceDirty && !agyReceiptStoreCorrupted)
            case .dirtyOrForeign, .pathLostOrReplaced, .ioError:
                slotAcceptable = false
            }
            if !slotAcceptable {
                agyReceiptStoreCorrupted = true
                agyInitReadWasContended = false
                agyLastOwnActiveToken = nil
                snapshot.health.agyHoldReason = "이전 실행이 정상 종료되지 않아 agy 자동 승인을 수동 보류했습니다. 터미널에서 직접 승인하거나 연결 설정에서 보류를 해제하세요."
            } else if !agyReceiptStoreCorrupted {
                let runToken = UUID().uuidString
                if agyOwnerLock.markActive(token: runToken) {
                    armedRunToken = runToken
                    agyOwnerRunToken = runToken
                    agyLastOwnActiveToken = runToken
                } else {
                    startArmFailed = true
                    agyOwnerLockBroken = true
                    agyReceiptStoreCorrupted = true
                    agyInitReadWasContended = false
                    agyLastOwnActiveToken = nil
                    snapshot.health.agyHoldReason = "agy 실행 상태 표식을 기록하지 못해 안전을 위해 agy 훅과 자동 승인을 차단했습니다."
                }
            }
        }
        remoteInputStopped = false
        agyPersistenceRunStop = AgyGlobalHold()
        syncAgyGlobalHold()
        try finishSubgroupDissolution()
        if poll { groupClearDiscoveryReady = false; startBackgroundJobMonitor() }
        if var state = try? groupOrchestration(), state.removeUndelivered() > 0 { try? saveGroupOrchestration(state) }
        if let state = try? groupOrchestration(), state.needsWatching { scheduleGroupDelivery() }
        refreshGroupWaits()
        if (try? loadGroupClears().contains { !$0.done }) == true { scheduleGroupClears() }
        refreshSessionGroupBadges()
        let socket = SocketServer(path: paths.socket, handler: { [weak self] message, peer in
            Task { @MainActor in self?.receive(message, from: peer) }
        }, disconnected: { [weak self] id in
            Task { @MainActor in self?.disconnect(id) }
        })
        try socket.start()
        started = true
        server = socket; monitoring.start(); invalidateObservationTasks()
        if startArmFailed {
            failClosedWithDurableAgyInvalidation(
                snapshot.health.agyHoldReason ?? "agy 실행 상태 표식을 기록하지 못해 안전을 위해 agy 훅과 자동 승인을 차단했습니다.",
                payload: "start_arm_failed\n"
            )
        }
        recoverOrRefreshAgyStateOnStart()
        if !isAgyGloballyHeld {
            let pendingConvs = allUnconfirmedAgyConversations()
            if !pendingConvs.isEmpty { scheduleAgyReceiptReconciliation(conversations: pendingConvs) }
        }
        questionAutomationStopped = false
        keepAwakeStopped = false
        mouseActivity.setEnabled(store.value("mouseActivity") == "true")
        snapshot.mouseActivity = mouseActivity.status
        var confirmations = QuestionConfirmationCache()
        reconcileAutomaticQuestionReplies(duplicatesBySession: duplicateQuestionIDsBySession(), confirmations: &confirmations)
#if DEBUG
        debugQuestionConfirmationDetections += confirmations.detectionCount
#endif
        let savedWeb = store.value("webEnabled")
        if networkIsolated {
            webStatus = Self.isolatedWebStatus
        } else if savedWeb == "true" || (savedWeb == nil && webByDefault) {
            do { try setWebEnabled(true) }
            catch {
                webStatus.enabled = true
                webStatus.detail = "웹 연결을 열지 못했습니다. \(error.localizedDescription)"
            }
        }
        if poll {
            if wakeObservers.isEmpty {
                let center = NSWorkspace.shared.notificationCenter
                wakeObservers = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification].map { name in
                    center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self, !self.remoteInputStopped else { return }
                            for host in ScreenHost.allCases { self.requestScreenRefresh(host) }
                            self.historyPollSignal.notify()
                            self.claudeHookSignals.values.forEach { $0.notify() }
                            let fencedIDs = Set(self.verifiedFencedCodexApprovals.keys)
                                .union(self.fencedCodexVerificationTasks.keys)
                                .union(self.screens.compactMap { $0.value.prompt.serverVerifiedFence ? $0.key : nil })
                            for id in fencedIDs { self.clearFencedCodexVerification(id) }
                            for id in Set(self.agyActiveLeases.keys).union(self.agyCorroborationTasks.keys).union(self.agyVSCodePermits.values.map(\.sessionID)) { self.revokeAgyLease(id) }
                            for id in self.screens.keys { self.scheduleScreenApproval(id) }
                        }
                    }
                }
            }
            appUpdates.start()
            startCodexAccountTransitionPolling()
            startCodexManagedServerPolling()
            if osPermissionMonitoringEnabled {
                let signal = RemoteTerminalChangeSignal()
                let observation = signal.observe()
                osPermissionOwnerObservers = OSPermissionAutomation.watchOwnerActivation { signal.notify() }
                osPermissionTask=Task { [weak self] in
                await observation.waitForChange(timeout: 0)
                while !Task.isCancelled {
                    await self?.refreshOSPermissions()
                    let pending = self?.osPermissionRequests.values.contains(where: \.isPending) == true || self?.osPermissionTransitions.isEmpty == false
                    await observation.waitForChange(timeout: pending ? 1 : 2)
                }
            }}
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshDiscovery()
                    if Task.isCancelled { break }
                    self?.scheduleGoalIntentRecovery()
                    self?.scheduleCohortRecovery()
                    do { try await Task.sleep(for: .seconds(4)) } catch { break }
                }
            }
            updateSessionMonitoringActivity()
            startObservationPolling()
            startMouseActivityPolling()
            let observation = keepAwakeSignal.observe()
            keepAwakeTask = Task { [weak self] in
                await observation.waitForChange(timeout: 0)
                while !Task.isCancelled, let self {
                    await self.evaluateKeepAwake()
                    let interval = KeepAwake.evaluationInterval(enabled: self.keepAwakeEnabled,
                        ownsSleepHold: self.keepAwakeSwitch.owned)
                    await observation.waitForChange(timeout: interval)
                }
            }
        }
    }
    public func stop() {
        for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        wakeObservers.removeAll()
        for signal in questionWriters.values { signal.notify() }
        for task in tabLabelRetries.values { task.cancel() }
        tabLabelRetries.removeAll()
        pendingTabLabels.removeAll()
        exitRecoveryTasks.values.forEach { $0.cancel() }
        invalidateHostIPC()
        backgroundJobMonitor?.cancel(); backgroundJobMonitor = nil; jobSnapshots.removeAll(); jobExitObservers.removeAll()
        groupClearTask?.cancel(); groupClearTask = nil; groupClearChanges.notify()
        for task in groupClearWorkers.values { task.cancel() }
        groupClearWorkers.removeAll()
        groupConnectionObservation = nil
        profileClearReads.values.forEach { $0.cancel() }
        profileClearReads.removeAll()
        profileClearOrigins.removeAll()
        profileAutosaveQueue.sync {} // Finish confirmed writes before application shutdown.
        groupConversationStarts.removeAll()
        groupReadScreens.removeAll()
        groupMCPIdentities.removeAll()
        invalidatedGroupConversationIDs.removeAll()
        retiredProviderIDs.removeAll()
        codexConnectionIndicators.removeAll()
        tabConversationTask?.cancel()
        tabConversationTask = nil
        tabConversationRetryAfter.removeAll()
        cohortExecutionTasks.values.forEach{$0.cancel()};cohortExecutionTasks.removeAll()
        goalRecoveryTask?.cancel();goalRecoveryTask=nil
        appUpdates.stop(); updateReceiver.stop()
        groupDeliveryTask?.cancel(); groupDeliveryTask = nil
        groupMailboxTask?.cancel(); groupMailboxTask = nil
        groupMailboxIdleSessions.removeAll()
        groupWaitTimer?.cancel(); groupWaitTimer = nil
        groupBadgeTask?.cancel(); groupBadgeTask = nil
        sessionRestartTasks.values.forEach { $0.cancel() }; sessionRestartTasks.removeAll()
        exitLaunchReads.values.forEach { $0.cancel() }; exitLaunchReads.removeAll()
        for task in codexApprovalTasks.values { task.cancel() };codexApprovalTasks.removeAll();codexApprovalEpochs.removeAll()
        codexApprovalSignals.removeAll()
        codexStatusHomes.removeAll()
        codexStatusObserver.update([], engine: self)
        codexApprovalDaemon.update([], engine: self)
        for entry in fencedCodexVerificationTasks.values { entry.task.cancel() }
        fencedCodexVerificationTasks.removeAll()
        for verified in verifiedFencedCodexApprovals.values { verified.lease.revoke() }
        verifiedFencedCodexApprovals.removeAll()
        for id in Set(agyActiveLeases.keys).union(agyCorroborationTasks.keys).union(agyVSCodePermits.values.map(\.sessionID)) {
            revokeAgyLease(id)
        }
        agyReceiptReconcileTask?.cancel(); agyReceiptReconcileTask = nil
        agyPendingReconcileConversations.removeAll()
        for entry in agyIdleCheckTasks.values { entry.task.cancel() }
        agyIdleCheckTasks.removeAll()
        for entry in agySessionStartCleanTasks.values { entry.task.cancel() }
        agySessionStartCleanTasks.removeAll()
        agyObservedCleanSessions.removeAll()
        endedAgySessionKeys.removeAll()
        endedAgySessionUptimes.removeAll()
        endedAgyEvictionWatermark = 0
        activeDiscoverySnapshotUptimes.removeAll()
        agySessionObservedUptime.removeAll()
        agyKnownProcessRecords.removeAll()
        agyDiscoveredConversations.removeAll()
        agyDiscoveryObserved = false
        let hadPendingInitAgyState = !agyPendingInitGuardOps.isEmpty || agyInitPendingSentinelToken != nil
        agyPendingInitGuardOps.removeAll()
        agyPendingInitGuardOpsOwnerCount = 0
        agyOnlineRiskyConversations.removeAll()
        agyGuardRevisions.removeAll()
        // Intentionally preserve any on-disk `agy-hook-guard-init-pending` sentinel across stop()
        // so a restart after stopping during init-lock contention fails closed instead of losing online risky guards.
        agyInitPendingSentinelToken = nil
        agyPersistenceRunStop.set(true)
        agyPersistenceRetryTask?.cancel(); agyPersistenceRetryTask = nil
        agyInitRecoveryTask?.cancel(); agyInitRecoveryTask = nil
        agyDurableInvalidationTask?.cancel(); agyDurableInvalidationTask = nil
        if agyPendingDurableInvalidation {
            if attemptDurableAgyInvalidationNow(payload: agyPendingDurableInvalidationPayload) {
                agyPendingDurableInvalidation = false
            }
        }
        // Drain any in-flight detached agy DB write before releasing `.agy-owner.lock`
        // so the next owner can never overlap with this instance's final persistence I/O.
        agyPersistenceWriteLock.withLock {}
        syncAgyGlobalHold()
        fencedCodexCheckCooldown.removeAll()
        loggedFencedCodexHold.removeAll()
        childParentLookup.removeAll()
        codexAccountTransitionEpoch = UUID()
        for entry in codexAccountInspectionTasks.values {entry.task.cancel()};codexAccountInspectionTasks.removeAll()
        codexAccountInspectionEpochs.removeAll()
        codexNativeAttachmentTask?.cancel();codexNativeAttachmentTask=nil;codexNativeAttachmentPending.removeAll()
        codexAccountTransitionTask?.cancel(); codexAccountTransitionTask = nil
        codexAccountCheckTask?.cancel();codexAccountCheckTask=nil
        codexAccountMembershipRefreshTask?.cancel();codexAccountMembershipRefreshTask=nil
        codexAccountObservedTargets=[];codexAccountMembershipVerifiedAt=nil
        codexManagedServerAutomaticTask?.cancel();codexManagedServerAutomaticTask=nil
        codexManagedServerStartTask?.cancel();codexManagedServerStartTask=nil
        codexAccountTransitionBusy=false;codexAccountNativeWakePending=false
        osPermissionEpoch=UUID()
        osPermissionTransitions.removeAll()
        osPermissionTask?.cancel();osPermissionTask=nil
        OSPermissionAutomation.removeOwnerObservers(osPermissionOwnerObservers)
        osPermissionOwnerObservers.removeAll()
        accountPINReader.invalidate()
        diagnosticPreparationTask?.cancel()
        for (id,var job) in diagnosticPreparations where job.phase=="running" {job.phase="cancelled";job.message="앱 종료로 진단 준비를 취소했습니다.";diagnosticPreparations[id]=job}
        codexDiagnostics.stop()
        agentAccounts.stop()
        tunnelStartEpoch = UUID()
        tunnelRefreshTask?.cancel();tunnelRefreshTask = nil
        tunnelPINSetupID=nil
        tunnelSetupID=nil
        cloudflareClient?.cancel()
        workersClient?.cancel()
        tunnelController?.stop(waitForExit:true); tunnelController=nil
        relayController?.stop();relayController=nil
        noticeKeyCache = nil
        remoteInputStopped = true
        for id in Array(codexProgressJobs.keys) {cancelCodexProgressCheck(id)}
        codexProgressTrackers.removeAll();codexProgressHistory.removeAll()
        if let history=terminalHistoryStore {Task {await history.stop()};terminalHistoryStore=nil}
        automationRuntime.stop()
        invalidateObservationTasks()
        for pending in claudeHookWaitTasks.values { pending.task.cancel() }; claudeHookWaitTasks.removeAll()
        claudeHookSignals.values.forEach { $0.notify() }; claudeHookSignals.removeAll()
        for pending in ptyContinuationTasks.values { pending.cancel() }
        ptyContinuationTasks.removeAll()
        for observer in ptyLifecycleObservers.values { observer.terminal.removeOutputObserver(observer.token) }
        ptyLifecycleObservers.removeAll()
        managedPTY.stop()
        testScreens.stopAll()
        webQuestions.clear()
        tmuxRelay.stop()
        revision &+= 1; pollTask?.cancel(); pollTask = nil
        updateSessionMonitoringActivity()
        historyPollTask?.cancel(); historyPollTask = nil
        for task in screenPollTasks.values { task.cancel() }; screenPollTasks.removeAll()
        requestedScreenRefresh.removeAll()
        approvalScreenRequestedAt.removeAll()
        gitBranchTask?.cancel(); gitBranchTask = nil
        keepAwakeTask?.cancel(); keepAwakeTask = nil
        mouseActivityTask?.cancel(); mouseActivityTask = nil
        mouseActivity.stop()
        questionAutomationStopped = true
        for id in Array(automaticQuestionReplies.keys) { cancelAutomaticQuestionReply(id) }
        for pending in terminalChoiceTasks.values { pending.task.cancel() }; terminalChoiceTasks.removeAll()
        manuallyChangedTerminalChoices.removeAll()
        terminalChoiceFailures.removeAll()
        heldTerminalInputs.removeAll()
        answeredTerminalChoices.removeAll()
        monitoring.stop()
        server?.stop(); server = nil
        // Drain again after closing the socket so no late hook or detached write can race with shutdown.
        agyPersistenceWriteLock.withLock {}
        let agyCleanForShutdown = !agyReceiptStoreCorrupted &&
            !agyPersistenceDirty &&
            !agyInitReadWasContended &&
            !agyPendingDurableInvalidation &&
            !hadPendingInitAgyState &&
            agyUnsealedStateBox.get() == nil
        if let activeToken = agyOwnerRunToken {
            if agyCleanForShutdown {
                _ = agyOwnerLock.markCleanIfActive(in: paths.directory, token: activeToken)
                agyLastOwnActiveToken = nil
            } else {
                let slotIntact = agyOwnerLock.isLiveActiveSlot(in: paths.directory, token: activeToken)
                if !slotIntact {
                    // Owner file was unlinked, replaced, or overwritten while dirty: never assume the old
                    // unlinked fd protects restart recovery. Release it and write `agy-hook-guard-unsaved`
                    // at the live directory path so the next engine fails closed.
                    agyLastOwnActiveToken = nil
                    agyOwnerLock.release()
                    _ = try? agyOwnerLock.withOwnership(in: paths.directory) {
                        _ = Self.writeExclusiveMarkerFile(
                            at: Self.agyHookGuardFailureMarkerURL(in: paths.directory),
                            payload: "owner_path_lost_stop\n"
                        )
                    }
                } else if !agyReceiptStoreCorrupted && agyPersistenceDirty && !agyInitReadWasContended && !hadPendingInitAgyState && !agyPendingDurableInvalidation {
                    // Keep `"active:<activeToken>\n"` on disk so any NEW process fails closed, while allowing
                    // the SAME engine instance to resume retrying its own dirty state if restarted.
                    agyLastOwnActiveToken = activeToken
                } else {
                    // Leave `"active:<activeToken>\n"` (or `"dirty\n"`) on disk and revoke same-instance reuse.
                    agyLastOwnActiveToken = nil
                }
            }
            agyOwnerRunToken = nil
        } else {
            if agyPersistenceDirty || agyReceiptStoreCorrupted || agyPendingDurableInvalidation {
                // Never acquire `LOCK_EX` on `.agy-owner.lock` from an unstarted instance: write the
                // permanent failure marker under shared ownership (`LOCK_SH`) instead.
                _ = try? agyOwnerLock.withOwnership(in: paths.directory) {
                    _ = Self.writeExclusiveMarkerFile(
                        at: Self.agyHookGuardFailureMarkerURL(in: paths.directory),
                        payload: "unstarted_dirty_stop\n"
                    )
                }
            }
            agyLastOwnActiveToken = nil
        }
        agyOwnerLock.release()
        webService?.stop(); webService = nil
        for pending in remoteInputReplies.values { pending.continuation.resume(throwing: AppError.message("앱이 종료되어 입력 전달 결과를 확인하지 못했습니다.")) }
        for pending in remoteRevealReplies.values { pending.continuation.resume(throwing: AppError.message("앱이 종료되어 원본 창 연결을 확인하지 못했습니다.")) }; remoteRevealReplies.removeAll()
        for pending in remoteScreenReads.values { pending.task.cancel() }
        for pending in remoteInitialReads.values { pending.read.task.cancel() }; remoteInitialReads.removeAll()
        remoteMonitorFrames.removeAll()
        observedModels.removeAll()
        appliedModels.removeAll()
        claudeFeedbackDismissals.removeAll()
        remoteInputReplies.removeAll(); remoteFrames.removeAll(); remoteObservedScreens.removeAll(); remoteScreenReads.removeAll(); remoteStreams.removeAll(); remoteOrcaBindings.removeAll(); screenAnalyses.removeAll(); screenAnalysisCacheBytes = 0
        remoteTerminalChanges.values.forEach { $0.notify() }; remoteTerminalChanges.removeAll()
        for capture in nativeWindowCaptures.values { capture.invalidate() }
        for capture in verifiedWindowCaptures.values { capture.invalidate() }
        for value in bridgeWindowCaptures.values { value.capture.invalidate() }; bridgeWindowCaptures.removeAll()
        // Quitting gives macOS its normal sleep back, without putting a closed Mac to sleep.
        keepAwakeStopped = true
        if !lanUpdateSleepTransferred { keepAwakeSwitch.releaseNow() }
        setKeepAwakeActivity(false)
    }

    static var isolatedWebStatus: RemoteNetworkStatus {
        var status = RemoteNetworkStatus()
        status.detail = "네트워크 격리 모드라 웹 서버가 꺼져 있습니다."
        return status
    }
    public func setWebEnabled(_ enabled: Bool, port: UInt16? = nil, bonjourEnabled: Bool = true, discoveryAddresses: (() -> [String])? = nil) throws {
        if enabled {
            guard !networkIsolated else { throw AppError.message("네트워크 격리 모드에서는 웹 서버를 켤 수 없습니다. 격리를 끄면 다시 켤 수 있습니다.") }
            if webService != nil {
                guard port != nil else { return }
                tunnelController?.stop(); tunnelController=nil; tunnelRestoreAttempted=false
                relayController?.stop();relayController=nil
                webService?.stop(); webService = nil
            }
            let nodeID = store.value("webNodeID") ?? UUID().uuidString
            try store.set("webNodeID", nodeID)
            let service = RemoteNetworkService(engine: self, nodeID: nodeID, bonjourEnabled: bonjourEnabled, loopbackOnly: webLoopbackOnly, discoveryAddresses: discoveryAddresses) { [weak self] status in
                guard let self else { return }
                self.webStatus = status
                if status.ready, let actualPort = status.port { try? self.store.set("webPort", String(actualPort)) }
                if status.ready { self.restoreTunnelIfRequested() }
            }
            let preferredPort = port ?? store.value("webPort").flatMap(UInt16.init) ?? 8765
            try service.start(port: preferredPort, allowPortFallback: port == nil)
            do { try store.set("webEnabled", "true") }
            catch { service.stop(); throw error }
            webService = service
        } else {
            try stopTunnel()
            try store.set("webEnabled", "false")
            testScreens.stopAll()
            webService?.stop(); webService = nil
        }
    }

    public func setLANUpdateEnabled(_ enabled: Bool) throws {
        try store.set("lanUpdateEnabled", enabled ? "true" : "false")
        let active = enabled && !networkIsolated
        if !active { webService?.cancelLANUpdate() }
        lanUpdate = Self.idleLANUpdate(enabled: active, isolated: networkIsolated)
    }
    private static func idleLANUpdate(enabled: Bool, isolated: Bool) -> LANUpdateStatus {
        var value = LANUpdateStatus(); value.enabled = enabled
        if !enabled {
            value.phase = "off"
            value.detail = isolated ? "네트워크 격리 모드라 같은 네트워크의 자동 업데이트가 꺼져 있습니다." : "같은 네트워크의 자동 업데이트가 꺼져 있습니다."
        }
        return value
    }
    /// Turn shared-computer isolation on or off. Turning it on stops the web
    /// server, LAN discovery, peer links, LAN updates and external tunnels
    /// before returning; the saved web preference is kept. Turning it off
    /// restores the web server unless the user had switched it off; a stopped
    /// tunnel stays off until the user starts it again.
    public func setNetworkIsolation(_ enabled: Bool) throws {
        guard enabled != networkIsolated else { return }
        try store.set("networkIsolation", enabled ? "true" : "false")
        networkIsolated = enabled
        lanUpdate = Self.idleLANUpdate(enabled: store.value("lanUpdateEnabled") != "false" && !enabled, isolated: enabled)
        if enabled {
            appUpdates.stop()
            try? stopTunnel()
            testScreens.stopAll()
            webService?.cancelLANUpdate()
            webService?.stop(); webService = nil
            webStatus = Self.isolatedWebStatus
        } else {
            webStatus = RemoteNetworkStatus()
            if store.value("webEnabled") != "false" { try setWebEnabled(true) }
            appUpdates.start()
        }
    }
    func updateLANUpdateStatus(_ value: LANUpdateStatus) {
        if lanUpdate != value { lanUpdate = value }; appUpdates.receive(value)
    }
    var lanUpdateWaitReason: String? {
        updateWaitReason(allowTunnelRestart:false)
    }
    func updateWaitReason(allowTunnelRestart:Bool) -> String? {
        if cloudflareStatus.busy || tunnelPINSetupID != nil {return "외부 접속 설정 중이라 업데이트를 기다립니다. 설정을 마치면 적용합니다."}
        if tunnelStatus.active && (!allowTunnelRestart || tunnelStatus.provider == .quick) { return tunnelStatus.provider == .quick && allowTunnelRestart ? "임시 주소는 앱 재시작 시 바뀝니다. Mac에서 임시 연결을 종료하면 업데이트합니다." : "외부 터널이 연결되어 업데이트를 기다립니다. 연결을 종료하면 적용합니다." }
        if codexDiagnostics.busy || diagnosticCollectingRequest != nil {return "Codex 진단이 진행 중입니다. 완료하거나 취소한 뒤 업데이트합니다."}
        if !sessionRestartTasks.isEmpty || !exitRecoveryTasks.isEmpty { return "세션의 재시작과 복구가 끝난 뒤 업데이트합니다." }
        if agentAccounts.busy {return "AI 계정 로그인이 진행 중입니다. 인증을 마치거나 취소한 뒤 업데이트합니다."}
        if managedPTY.inventory.contains(where: { (try? managedPTY.terminal($0.ptyID).isRunning) == true }) { return "별도 PTY가 실행 중이라 업데이트를 기다립니다. 원본 터미널은 계속 실행됩니다." }
        if !remoteInputSessions.isEmpty || !remotePTYInput.isEmpty || !automaticInputSessions.isEmpty ||
            !sendingMessages.isEmpty || !replyingQuestions.isEmpty || !clearingCodexQueues.isEmpty ||
            !remoteInputReplies.isEmpty || automaticQuestionReplies.values.contains(where: { $0.sending }) ||
            remoteInputUntil.values.contains(where: { $0 > Date() }) {
            return "입력 전송이 끝난 뒤 업데이트합니다."
        }
        if !webQuestions.pending().isEmpty || !testScreens.active.isEmpty { return "웹 질문과 화면 공유가 끝난 뒤 업데이트합니다." }
        return nil
    }

    public func remoteSessionViews() -> [RemoteSessionView] {
        let candidates = snapshot.sessions.filter { $0.phase != .ended || $0.interruption?.needsAttention == true ||
            ($0.interruption?.resumedSessionID != nil && Date().timeIntervalSince($0.interruption?.recoveredAt ?? .distantPast) < 300) }
        // The helper status is shared by every Terminal tab. Read its cached
        // state lazily once per inventory instead of locking the XPC client for
        // each session or probing it when no readable Terminal tab exists.
        var terminalKeysAvailable: Bool?
        return candidates.compactMap { session -> RemoteSessionView? in
            let canRead = remoteCanRead(session) || nativeWindowCapture(for: session) != nil || usesOrcaSnapshot(session)
            let ptyID = session.id.hasPrefix("pty:") ? String(session.id.dropFirst(4)) : ptySessionBindings[session.id]
            let terminal = ptyID.flatMap { try? managedPTY.terminal($0) }
            if let terminal, !terminal.isRunning { return nil }
            let pty = terminal?.descriptor
            let keys: [String]
            if canRead && (!usesOrcaSnapshot(session) || remoteCanRead(session)) {
                if session.terminal == .terminal {
                    if terminalKeysAvailable == nil { terminalKeysAvailable = self.terminalInputAvailable() }
                    keys = remoteKeys(session, terminalInputAvailable: terminalKeysAvailable)
                } else { keys = remoteKeys(session) }
            } else { keys = [] }
            return RemoteSessionView(session: session,
                title: session.customization?.title.isEmpty == false ? session.customization!.title : session.terminalTitle ?? session.project,
                phaseTitle: session.phaseTitle, canApprove: session.canApprove, canReveal: session.canReveal,
                canRead: canRead, inputReason: remoteInputReason(session), keys: keys,
                ptyID: pty?.ptyID, pty: pty)
        }
    }
    public func remoteHistory(sessionID: String) throws -> [AuditEvent] {
        guard let session = snapshot.sessions.first(where:{$0.id == sessionID}) else { throw RemoteHTTPError(404,"세션을 찾을 수 없습니다.") }
        let members = Set([session.id]+session.backgroundChildren.map(\.id))
        return Array(snapshot.events.filter {members.contains($0.sessionID) || $0.originSessionID.map(members.contains) == true}.prefix(12))
    }
    private func synchronizePTYContainers() {
        let inventory = managedPTY.inventory
        let activePTYs = Set(sessions.values.filter { $0.agent != .shell && $0.phase != .ended }.compactMap { ptySessionBindings[$0.id] })
        for terminal in inventory {
            let id = "pty:" + terminal.ptyID
            let running = (try? managedPTY.terminal(terminal.ptyID).isRunning) == true
            if running, activePTYs.contains(terminal.ptyID) { sessions.removeValue(forKey: id); continue }
            var session = AgentSession(id: id, agent: .shell, pid: terminal.pid, started: terminal.streamID, tty: terminal.tty, cwd: terminal.cwd, terminal: .pty)
            session.terminalTitle = "PTY · " + URL(fileURLWithPath: terminal.cwd).lastPathComponent
            session.channel = running ? .ptyScreen : .none
            session.phase = running ? .idle : .ended
            session.detail = terminal.exitCode.map { "PTY 종료 · 종료 코드 \($0). 마지막 출력은 계속 볼 수 있습니다." } ?? "PTY 화면을 눌러 직접 입력하세요. Codex·Claude를 실행하면 자동 승인도 사용할 수 있습니다."
            sessions[id] = session
        }
        let keep = Set(inventory.map { "pty:" + $0.ptyID })
        for id in Array(sessions.keys) where id.hasPrefix("pty:") && !keep.contains(id) { sessions.removeValue(forKey: id) }
    }
    private enum ProfileObservation {
        case restore, captureSessions, captureLayout, validateLayout, validateSessions, validateWithScreen
    }

    public func terminalProfileCandidates(includeLayout:Bool = true, refreshForSaving:Bool = false, sessionIDs:Set<String>? = nil) async throws -> [TerminalProfileCandidate] {
        let mode:ProfileObservation = includeLayout ? .captureLayout : (refreshForSaving ? .validateWithScreen : .restore)
        return try await terminalProfileCandidates(mode,sessionIDs:sessionIDs)
    }

    public func terminalProfileSaveCandidates(readWindowLayout:Bool, sessionIDs:Set<String>? = nil, savedEntries:[TerminalProfileEntry] = []) async throws -> [TerminalProfileCandidate] {
        let mode:ProfileObservation
        if sessionIDs == nil {mode = readWindowLayout ? .captureLayout : .captureSessions}
        else {mode = readWindowLayout ? .validateLayout : .validateSessions}
        return try await terminalProfileCandidates(mode,sessionIDs:sessionIDs,savedEntries:savedEntries)
    }

    private struct ProfileConversation {
        let revision = UUID()
        let session: AgentSession
        let id: UUID
        let home: String?
        let name: String?
        let confirmedInStatus: Bool

        func matches(_ current: AgentSession, home: String?) -> Bool {
            guard self.home == home, session.pid == current.pid, session.started == current.started,
                  session.tty == current.tty, session.cwd == current.cwd, session.terminal == current.terminal else { return false }
            return current.terminalTitle.map(TerminalProfileTabTitles.stable) == session.terminalTitle.map(TerminalProfileTabTitles.stable) ||
                (name != nil && name == CodexProfileConversationBinding.terminalName(current.terminalTitle, cwd: current.cwd))
        }
    }
    private var profileConversations: [String: ProfileConversation] = [:]
    private var profileConversationQueries: [String: UUID] = [:]

    func canReadTabConversation(_ runtime: String) -> Bool {
        profileConversationQueries[runtime] == nil && !groupStatusQueries.contains(runtime)
    }

    func rememberTabConversation(_ live: SessionGroupLiveSession, id: UUID, home: String, name: String?) {
        profileConversations[live.id] = ProfileConversation(session: live.session, id: id, home: home, name: name, confirmedInStatus: true)
        groupStatusIdentities[live.id] = GroupStatusIdentity(session: live.session, conversationID: id.uuidString.lowercased(),
                                                            home: home, terminalName: name)
        clearFencedCodexVerification(live.id)
    }

    private func canQueryProfileStatus(_ session: AgentSession, screen: String) async -> Bool {
        if CodexStatusIdentity.canQuery(screen) {
            // An unselected tab can both open and dismiss its own status
            // modal. The shared query rechecks the stream before every key.
            if hasBackgroundStatusInput(session), screenAdapters[.terminal]?.backgroundInput != nil { return true }
        } else if CodexStatusIdentity.modalPage(screen) != .overview { return false }
        return await canNavigateCodexStatus(session)
    }

    public func resolveProfileConversation(_ candidate: TerminalProfileCandidate) async throws -> TerminalProfileCandidate {
        try await resolveProfileConversation(candidate, remember: true)
    }

    private func resolveProfileConversation(_ candidate: TerminalProfileCandidate, remember: Bool) async throws -> TerminalProfileCandidate {
        let runtime = candidate.id
        let changed = AppError.message("조회하는 동안 원래 탭이나 대화가 바뀌었습니다. 현재 세션을 다시 불러와주세요.")
        guard let original = sessions[runtime], original.agent == .codex, original.phase != .ended,
              original.agent.rawValue == candidate.entry.agent, TerminalProfileEntry.path(original.cwd),
              candidate.tty.map({ $0 == original.tty }) ?? (original.cwd == candidate.entry.cwd),
              (original.terminal == .iterm && candidate.entry.host == .iterm ||
                original.terminal == .terminal && candidate.entry.host == .terminal) else { throw changed }
        guard profileConversationQueries[runtime] == nil else { throw AppError.message("이미 이 탭의 대화를 조회하고 있습니다.") }
        profileConversations = profileConversations.filter { sessions[$0.key].map { $0.phase != .ended } == true }
        profileConversations.removeValue(forKey: runtime)
        let ticket = UUID(), epoch = observationEpoch
        profileConversationQueries[runtime] = ticket
        defer { if profileConversationQueries[runtime] == ticket { profileConversationQueries.removeValue(forKey: runtime) } }
        func observe() async throws -> SessionGroupLiveSession {
            let rows = try await readSessionGroupSessions(selectedIDs: [runtime], reconcile: false, useStatusCache: false, priority: .userInitiated)
            try Task.checkCancellation()
            guard observationEpoch == epoch, profileConversationQueries[runtime] == ticket, var row = rows.first, row.id == runtime,
                  row.session.pid == original.pid, row.session.started == original.started,
                  row.session.tty == original.tty, row.session.cwd == original.cwd, row.session.terminal == original.terminal else { throw changed }
            if let id = row.conversationID, currentCodexID(runtime, id) == nil {
                row.conversationID = nil
                row.codexDirectory = nil
            }
            if let expected = candidate.entry.providerHome, row.providerHome != expected {
                guard row.conversationID == nil, try await questionTransport.queueHome(original).home == expected,
                      profileConversationQueries[runtime] == ticket, observationEpoch == epoch else { throw changed }
                row.providerHome = expected
            }
            return row
        }
        let first = try await observe()
        let id: String
        var name: String?
        var confirmedHome = first.providerHome
        var modalID: UUID?
        var queriedStatus = false
        if !first.providerIdentityAmbiguous, let known = first.conversationID.flatMap(UUID.init(uuidString:)) {
            id = known.uuidString.lowercased()
        } else {
            guard remoteCanRead(original) else { throw AppError.message("연결 설정에서 이 탭의 터미널 앱을 연결한 뒤 다시 조회해주세요.") }
            let frame = await conversationFrame(original)
            let screen = frame?.contents
            if let visible = screen.flatMap(CodexStatusIdentity.visibleModalSessionID) {
                var target = try await questionTransport.queueHome(original)
                guard first.providerHome == nil || target.home == first.providerHome else { throw changed }
                target.threadID = visible.uuidString.lowercased()
                if target.queueAvailable {
                    if let validateVisible = codexQueue.validateVisibleSession { try await validateVisible(target) }
                    else { try await codexQueue.validate(target, original.cwd) }
                }
                confirmedHome = target.home
                modalID = visible
                id = target.threadID
            } else if !first.providerIdentityAmbiguous, let screen, let resumed = await visibleProfileResumeID(original, screen: screen),
                      currentCodexID(runtime, resumed.uuidString) != nil {
                id = resumed.uuidString.lowercased()
            } else if !first.providerIdentityAmbiguous, screen.map(CodexStatusIdentity.isWelcomeReset) != true,
                      let named = await profileNamedConversation(original, home: first.providerHome, frame: frame), currentCodexID(runtime, named.id) != nil {
                confirmedHome = named.home
                id = named.id
                name = named.name
            } else if let screen, await canQueryProfileStatus(original, screen: screen) {
                id = try await statusConversationID(original, backgroundOnly: true, markRepeatedCard: true)
                confirmedHome = try await questionTransport.queueHome(original).home
                guard first.providerHome == nil || confirmedHome == first.providerHome else { throw changed }
                queriedStatus = true
            } else {
                throw AppError.message("이 탭의 대화 ID를 확인하지 못했습니다. 프로필에서 이어갈 대화를 선택하거나 대화 ID를 입력해주세요.")
            }
        }
        guard let uuid = currentCodexID(runtime, id) else { throw changed }
        var evidence = first
        evidence.providerHome = confirmedHome
        evidence.conversationID = uuid.uuidString.lowercased()
        let settingsReader = profileExecutionSettingsReader
        let settings = await Task.detached(priority: .userInitiated) { [evidence] in settingsReader(evidence) }.value
        if let modalID, await conversationFrame(original, includeTitle: false).map(\.contents).flatMap(CodexStatusIdentity.visibleModalSessionID) != modalID { throw changed }
        let last = try await observe()
        guard !last.providerIdentityAmbiguous || modalID != nil || queriedStatus,
              first.workingDirectory == last.workingDirectory, currentCodexID(runtime, id) != nil,
              last.providerHome == first.providerHome || last.providerHome == confirmedHome,
              last.conversationID.map({ UUID(uuidString: $0) == uuid }) ?? (first.conversationID == nil)
        else { throw changed }
        // Only name-based evidence depends on the terminal title.
        if let name, last.conversationID == nil,
           last.session.terminalTitle.map(TerminalProfileTabTitles.stable) != original.terminalTitle.map(TerminalProfileTabTitles.stable),
           CodexProfileConversationBinding.terminalName(last.session.terminalTitle, cwd: original.cwd) != name {
            throw changed
        }
        if name == nil, last.conversationID == nil,
           let before = CodexProfileConversationBinding.terminalName(original.terminalTitle, cwd: original.cwd),
           let after = CodexProfileConversationBinding.terminalName(last.session.terminalTitle, cwd: original.cwd),
           before != after { throw changed }
        if remember, last.conversationID == nil {
            profileConversations[runtime] = ProfileConversation(session: last.session, id: uuid, home: confirmedHome, name: name,
                                                               confirmedInStatus: modalID != nil || queriedStatus)
        }
        var result = candidate
        // A name-only profile selection belongs to the open draft. Publishing
        // it would let a welcome screen retire a UUID never bound to this TUI.
        if remember, name == nil { rememberCodexDirectories([evidence]) }
        if result.entry.cwd != last.workingDirectory {
            result.entry.cwd = last.workingDirectory
            result.conversations = []
        }
        result.entry.conversationID = uuid.uuidString.lowercased()
        result.entry.providerHome = confirmedHome
        result.entry.executionSettings = settings
        result.pendingConversationLookup = false
        result.captureIssue = nil
        result.detail = nil
        return result
    }

    private func visibleProfileResumeID(_ session: AgentSession, screen: String) async -> UUID? {
        guard let record = records.first(where: { $0.key == session.id && $0.agent == .codex }) else { return nil }
        let readArguments = processArgumentsReader
        guard let id = await Task.detached(priority: .userInitiated, operation: {
            readArguments(record).flatMap(SessionRestartCommand.codexResumeID(arguments:))
        }).value, CodexStatusIdentity.showsResumedThread(id, screen: screen) else { return nil }
        return id
    }

    private func terminalProfileCandidates(_ mode:ProfileObservation, sessionIDs:Set<String>?, savedEntries:[TerminalProfileEntry] = []) async throws -> [TerminalProfileCandidate] {
        let collectChoices = mode == .captureSessions || mode == .captureLayout
        let exactLayout = mode == .captureLayout || mode == .validateLayout
        let savedSlots = savedEntries.filter { $0.host == .terminal && $0.terminalTab != nil }
        let allowScreenIdentity = exactLayout || mode == .validateWithScreen
        let allowObservedTitle = allowScreenIdentity
        guard !remoteInputStopped else {throw AppError.message("앱이 종료 중입니다.")}
        let epoch = observationEpoch
        let targets = snapshot.sessions.filter {
            $0.agent != .shell && $0.phase != .ended && $0.pid > 0 && !isBackgroundGroupSession($0) && (sessionIDs?.contains($0.id) ?? true)
        }
        let targetsByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        guard targets.count<=128 else {throw AppError.message("프로필에는 최대 128개 세션을 저장합니다.")}
        let reader=groupProcessReader
        let pids = Set(targets.map(\.pid))
        let observed=try await readSessionGroupSessions(selectedIDs: Set(targetsByID.keys), reconcile:false, useStatusCache:savedSlots.isEmpty, priority:.userInitiated,
                                                       shareMetadata: collectChoices && savedSlots.isEmpty)
        let identities = Dictionary(uniqueKeysWithValues: observed.map { live in
            var row = live
            if row.session.agent == .codex, let id = row.conversationID, currentCodexID(row.id, id) == nil {
                row.conversationID = nil
                row.codexDirectory = nil
            }
            return (row.id, row)
        })
        let needsTitle = targets.filter { session in
            guard !allowObservedTitle, session.agent == .codex,
                  let row = identities[session.id] else { return false }
            return row.conversationID == nil && !row.providerIdentityAmbiguous
        }
        let tabTitles = await profileTabTitles(needsTitle)
        var result:[TerminalProfileCandidate]=[]
        // Only unresolved processes need a server lookup. Keep the observed
        // tab order independent of the order in which servers respond.
        let approvals = Dictionary(uniqueKeysWithValues: targets.compactMap { session -> (String, String)? in
            guard session.agent == .codex, let thread = session.codexApprovalBinding?.threadID,
                  currentCodexID(session.id, thread) != nil else { return nil }
            return (session.id, thread)
        })
        let requests = targets.compactMap { session -> ProfileConversationRequest? in
            guard session.agent == .codex, let row = identities[session.id],
                  row.session.tty == session.tty, row.session.cwd == session.cwd, row.conversationID == nil else { return nil }
            let needsName = allowObservedTitle || mode == .restore || tabTitles[session.id] != nil || !savedSlots.isEmpty
            return .init(session: session, approval: approvals[session.id], needsName: needsName, collectChoices: collectChoices)
        }
        let batch = ProfileConversationBatch()
        try await batch.prepare(requests, engine: self)
        var namedCodexBindings:[String:String]=[:]
        var layoutNamedBindings=Set<String>()
        var explicitCodexBindings:[String:String]=[:]
        var profileRevisions:[String:UUID]=[:]
        func unresolved(_ candidate: TerminalProfileCandidate, _ message: String) throws -> TerminalProfileCandidate {
            if mode == .restore { throw AppError.message(message) }
            return candidate.requiringReview(message)
        }
        for session in targets {
            try Task.checkCancellation()
            let title=String(session.displayedTerminalTitle.components(separatedBy:.newlines).joined(separator:" ").unicodeScalars.filter {!CharacterSet.controlCharacters.contains($0)}.map(String.init).joined().prefix(256))
            var entry=TerminalProfileEntry(title:title,agent:session.agent.rawValue,cwd:session.cwd,conversationID:"",host:session.terminal == .iterm ? .iterm:.terminal)
            guard let identity=identities[session.id], identity.session.tty==session.tty, identity.session.cwd==session.cwd else {
                result.append(try unresolved(.init(id:session.id,entry:entry), "대화 ID 확인 중 원래 세션이 종료되었거나 변경되었습니다."))
                continue
            }
            entry.providerHome = identity.inheritsClaudeConfigHome ? nil : identity.providerHome
            entry.cwd = identity.workingDirectory
            var choices:[CodexProfileConversation]=[],detail:String?
            if let id=identity.conversationID.flatMap(UUID.init(uuidString:)) {entry.conversationID=id.uuidString.lowercased()}
            if session.agent == .codex {
                let approval = approvals[session.id]
                if let proof = profileConversations[session.id],
                   currentCodexID(session.id, proof.id.uuidString) == nil ||
                   [identity.conversationID, approval].compactMap({ $0 }).contains(where: { UUID(uuidString: $0) != proof.id }) {
                    profileConversations.removeValue(forKey: session.id)
                }
                if entry.conversationID.isEmpty {
                    do {
                        let source = try batch.source(for: session)
                        entry.providerHome = source.target.home
                        if let thread = approval {
                            if let error = source.validationError { detail = "현재 대화를 확인하지 못했습니다: " + error.localizedDescription }
                            else {
                                entry.conversationID = thread
                                explicitCodexBindings[session.id] = thread
                            }
                        }
                        let title = allowObservedTitle ? session.terminalTitle : tabTitles[session.id]
                        if let list = batch.list(home: source.target.home, cwd: session.cwd) {
                            let conversations = try list.get()
                            if collectChoices {choices=conversations.map {CodexProfileConversation(id:$0.id,title:$0.title)}}
                            let approvalThread = approval?.lowercased()
                            let listedApproval = approvalThread.flatMap { id in conversations.first { $0.id.lowercased() == id } }
                            if entry.conversationID.isEmpty,
                               let bound = namedConversation(session, title: title, cwd: session.cwd, in: conversations),
                               let name = bound.name,
                               listedApproval == nil || listedApproval?.id == bound.id {
                                entry.conversationID=bound.id
                                namedCodexBindings[session.id]=name.precomposedStringWithCanonicalMapping
                            }
                        }
                        if !entry.conversationID.isEmpty {detail=nil}
                        else if detail==nil {
                            detail = choices.isEmpty ? "이 탭에 연결된 Codex 대화 ID를 확인할 수 없습니다." :
                                "이 작업 폴더의 대화 목록만으로는 현재 탭의 대화를 식별할 수 없습니다."
                        }
                    } catch {
                        if entry.conversationID.isEmpty && detail == nil { detail = "현재 대화를 확인하지 못했습니다: "+error.localizedDescription }
                    }
                }
                if approval == nil, identity.conversationID == nil,
                   let proof = profileConversations[session.id], proof.matches(session, home: entry.providerHome),
                   !identity.providerIdentityAmbiguous || proof.confirmedInStatus,
                   remoteCanRead(session) {
                    if !entry.conversationID.isEmpty, UUID(uuidString: entry.conversationID) != proof.id {
                        let row = TerminalProfileCandidate(id: session.id, entry: entry, tty: session.tty, canQueryConversation: true)
                        result.append(try unresolved(row, "저장할 대화와 탭의 대화 이름이 다릅니다. 현재 탭의 대화 ID를 다시 확인해주세요."))
                        continue
                    }
                    entry.conversationID = proof.id.uuidString.lowercased()
                    profileRevisions[session.id] = proof.revision
                    detail = nil
                }
            } else if entry.conversationID.isEmpty {
                if let id=sessions[session.id]?.providerID.flatMap(UUID.init(uuidString:)) {
                    entry.conversationID=id.uuidString.lowercased()
                } else {detail="현재 대화 ID를 확인하지 못했습니다. 대화 ID를 입력하거나 새 CLI 실행을 선택해주세요."}
            }
            if ![TerminalKind.terminal,.iterm].contains(session.terminal) {
                detail=(detail.map {$0+" "} ?? "")+"이 세션은 새 Terminal 창에서 복원합니다."
            }
            let supported = [.terminal,.iterm].contains(session.terminal)
            result.append(.init(id:session.id,entry:entry,conversations:choices,detail:detail,tty:supported ? session.tty:nil, canQueryConversation: session.agent == .codex && supported))
        }
        if allowScreenIdentity {
            let unresolved = result.compactMap { candidate -> AgentSession? in
                guard candidate.captureIssue == nil, candidate.canQueryConversation, candidate.entry.conversationID.isEmpty else { return nil }
                return targetsByID[candidate.id]
            }
            let names = try await profileTabNames(unresolved)
            for index in result.indices {
                guard let named = names[result[index].id] else { continue }
                result[index].entry.conversationID = named.id
                result[index].entry.providerHome = named.home
                result[index].detail = nil
            }
        }
        let terminalTTYs=result.filter {$0.entry.host == .terminal}.compactMap(\.tty)
        var locatedTTYs = Set<String>()
        // Native macOS tab groups can span multiple Apple Event windows. Include siblings
        // even when saving one selected row so the window and tab ordinals keep their meaning.
        let inventory = snapshot.sessions.filter {
            $0.terminal == .terminal && $0.agent != .shell && $0.pid > 0 && $0.phase != .ended && !isBackgroundGroupSession($0)
        }
        let inventoryTTYs = Array(Set(inventory.map(\.tty))).sorted()
        let needsSavedSlot = result.contains { candidate in
            candidate.entry.host == .terminal && candidate.tty != nil && savedSlots.contains { $0.cwd == candidate.entry.cwd && $0.agent == candidate.entry.agent }
        }
        if !terminalTTYs.isEmpty && (exactLayout || needsSavedSlot) {
            // A layout is optional metadata. A failed layout read must not
            // invalidate an independently verified process or conversation.
            var layout: [TerminalProfileTabSnapshot] = []
            var departed = Set<String>()
            do { layout = try await terminalProfileLayoutReader(inventoryTTYs) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                if exactLayout {
                    let inventoryPIDs = Set(inventory.map(\.pid))
                    let records = try await Task.detached(priority:.userInitiated) { ProcessDiscovery.index(try reader(inventoryPIDs)) }.value
                    for session in inventory where records[session.pid]?.key != session.id || sessions[session.id]?.phase == .ended {
                        departed.insert(session.id)
                    }
                    if !departed.isEmpty {
                        let remaining = Set(inventory.filter { !departed.contains($0.id) }.map(\.tty))
                        do { layout = try await terminalProfileLayoutReader(remaining.sorted()) }
                        catch is CancellationError { throw CancellationError() }
                        catch { try Task.checkCancellation() }
                    }
                }
            }
            try Task.checkCancellation()
            if !layout.isEmpty || exactLayout {
                let found = Set(layout.map(\.tty))
                for index in result.indices {
                    let candidate = result[index]
                    if candidate.entry.host == .terminal, let tty = candidate.tty, !found.contains(tty),
                       departed.contains(candidate.id) || sessions[candidate.id]?.phase == .ended || sessions[candidate.id] == nil {
                        result[index] = try unresolved(candidate, "배치를 읽는 동안 세션이 종료되었습니다.")
                        result[index].tty = nil
                        result[index].canQueryConversation = false
                    }
                }
                let positioned = (try? TerminalProfileTopology.apply(layout, to:result, availableOnly:true)) ?? result
                if exactLayout { result = positioned }
                let positions = Dictionary(uniqueKeysWithValues: positioned.map { ($0.id,$0.entry) })
                let layoutRequests = result.compactMap { candidate -> ProfileConversationRequest? in
                    let entry = candidate.entry
                    guard candidate.captureIssue == nil, candidate.tty != nil, entry.agent == "codex",
                          let home = entry.providerHome, batch.list(home: home, cwd: entry.cwd) == nil,
                          let position = positions[candidate.id]?.terminalTab,
                          CodexProfileConversationBinding.terminalName(position.customTitle, cwd: entry.cwd) != nil,
                          let session = targetsByID[candidate.id] else { return nil }
                    return .init(session: session, approval: nil, needsName: true, collectChoices: false,
                                 layoutScope: .init(home: home, cwd: entry.cwd))
                }
                try await batch.prepare(layoutRequests, engine: self)
                for index in result.indices {
                    let candidate = result[index]
                    guard candidate.captureIssue == nil, let tty = candidate.tty, let position = positions[candidate.id]?.terminalTab else { continue }
                    let entry = candidate.entry
                    let title = position.customTitle
                    var bound: CodexQueueConversation?
                    if entry.agent == "codex", let home = entry.providerHome, let session = targetsByID[candidate.id],
                       let items = try? batch.list(home: home, cwd: entry.cwd)?.get() {
                        bound = namedConversation(session, title: title, cwd: entry.cwd, in: items)
                    }
                    if bound == nil, entry.agent == "codex", entry.conversationID.isEmpty,
                       identities[candidate.id]?.providerIdentityAmbiguous == false,
                       let title, let home = entry.providerHome, let session = targetsByID[candidate.id],
                       let name = CodexProfileConversationBinding.terminalName(title, cwd: entry.cwd),
                       let id = await Task.detached(priority: .userInitiated, operation: {
                           CodexGroupNamedConversation.lookup(title: title, cwd: entry.cwd, home: home)
                       }).value,
                       var target = try? await questionTransport.queueHome(session), target.home == home {
                        target.threadID = id
                        if (try? await codexQueue.validate(target, entry.cwd)) != nil {
                            bound = .init(id: id, title: name, name: name)
                        }
                    }
                    if let match = bound, currentCodexID(candidate.id, match.id) == nil { bound = nil }
                    let saved = savedSlots.filter { prior in
                        guard let slot = prior.terminalTab, prior.agent == entry.agent, prior.cwd == entry.cwd,
                              (prior.providerHome == nil || prior.providerHome == entry.providerHome), slot.windowOrder == position.windowOrder,
                              slot.tabOrder == position.tabOrder else { return false }
                        let oldTitle = slot.customTitle ?? prior.title
                        let currentTitle = title ?? entry.title
                        return bound != nil || (!currentTitle.isEmpty &&
                            TerminalProfileTabTitles.stable(currentTitle) == TerminalProfileTabTitles.stable(oldTitle))
                    }
                    let prior = saved.count == 1 ? saved[0] : nil
                    guard exactLayout || prior != nil else { continue }
                    if identities[candidate.id]?.providerIdentityAmbiguous == false, let bound, let name = bound.name {
                        // Approval routing can still point to an earlier conversation on this same TTY.
                        // Keep independent process/turn evidence authoritative.
                        let approvalOnly = explicitCodexBindings.removeValue(forKey:candidate.id) != nil
                        if !approvalOnly, namedCodexBindings[candidate.id] == nil, !entry.conversationID.isEmpty, UUID(uuidString:entry.conversationID) != UUID(uuidString:bound.id) {
                            result[index] = try unresolved(candidate, "\(tty)의 현재 대화 ID와 탭 제목이 가리키는 대화가 다릅니다. 해당 탭의 대화를 다시 확인해주세요.")
                            continue
                        }
                        result[index].entry.conversationID = bound.id
                        result[index].detail = nil
                        namedCodexBindings[candidate.id] = name.precomposedStringWithCanonicalMapping
                        layoutNamedBindings.insert(candidate.id)
                    } else if let title, !title.isEmpty, namedCodexBindings[candidate.id] != nil {
                        let reason = "대화를 확인하는 동안 Terminal 탭 제목이 바뀌었습니다. 이 탭의 대화 ID를 다시 확인해주세요."
                        if collectChoices, let session = targetsByID[candidate.id], remoteCanRead(session) {
                            namedCodexBindings.removeValue(forKey: candidate.id)
                            result[index].entry.conversationID = ""
                            result[index].entry.executionSettings = nil
                            result[index].detail = reason
                        } else {
                            result[index] = try unresolved(candidate, reason)
                        }
                        continue
                    } else if entry.agent == "codex", prior != nil, entry.conversationID.isEmpty || profileRevisions[candidate.id] != nil,
                              let session = targetsByID[candidate.id], remoteCanRead(session) {
                        // The old UUID is only historical. Query the live process on the located TTY.
                        profileRevisions.removeValue(forKey:candidate.id)
                        if collectChoices {
                            result[index].entry.conversationID = ""
                            result[index].entry.executionSettings = nil
                            if !exactLayout { result[index].entry.terminalTab = prior?.terminalTab }
                            continue
                        }
                        do { result[index] = try await resolveProfileConversation(candidate, remember:false) }
                        catch is CancellationError { throw CancellationError() }
                        catch {
                            result[index].entry.conversationID = ""
                            result[index].entry.executionSettings = nil
                            result[index].detail = error.localizedDescription
                        }
                    }
                    if result[index].entry.resumesConversation && (prior != nil || layoutNamedBindings.contains(candidate.id) || entry.conversationID.isEmpty) {
                        locatedTTYs.insert(tty)
                        if !exactLayout, var retained = prior?.terminalTab {
                            retained.customTitle = position.customTitle
                            result[index].entry.terminalTab = retained
                        }
                    }
                }
            }
        }
        if collectChoices {
            try await batch.appendHistory(to: &result, reads: sessionMetadataReads)
        }
        if mode != .restore {
            let settingsReader = profileExecutionSettingsReader
            let inputs = result.enumerated().compactMap { index, candidate -> (Int, SessionGroupLiveSession)? in
                let entry = candidate.entry
                guard let session = targetsByID[candidate.id], UUID(uuidString: entry.conversationID) != nil else { return nil }
                let home = entry.providerHome ?? TerminalProfileExecutionSettingsReader.home(for: session.agent)
                var live = SessionGroupLiveSession(session: session, conversationID: entry.conversationID, providerHome: home)
                live.codexDirectory = identities[candidate.id]?.codexDirectory
                live.codexObservation = identities[candidate.id]?.codexObservation
                return (index, live)
            }
            let settings = try await sessionMetadataReads.map(inputs, priority: .userInitiated) { index, live in (index, settingsReader(live)) }
            for (index, value) in settings {
                let entry = result[index].entry
                result[index].entry.executionSettings = value
                if value == nil || (entry.agent == "codex" && value?.serviceTier == nil) {
                    result[index].detail = (result[index].detail.map { $0 + " " } ?? "") + "일부 실행 설정은 CLI 기본값을 사용합니다."
                }
            }
        }
        let fresh=try await Task.detached(priority:.userInitiated) {ProcessDiscovery.index(try reader(pids))}.value
        try Task.checkCancellation()
        guard observationEpoch == epoch, !remoteInputStopped else { throw CancellationError() }
        func validate(_ candidate: TerminalProfileCandidate) throws {
            func changed(_ evidence: String) -> AppError {
                .message("\(candidate.tty ?? candidate.entry.title)에서 확인한 정보가 바뀌었습니다(\(evidence)). 현재 세션을 다시 불러와주세요.")
            }
            guard let original = targetsByID[candidate.id], let current = sessions[candidate.id], current.phase != .ended,
                  !isBackgroundGroupSession(current), current.tty == original.tty, current.terminal == original.terminal,
                  current.pid == original.pid, current.started == original.started, current.cwd == original.cwd,
                  let process = fresh[original.pid], process.key == original.id, process.agent == original.agent,
                  "/dev/"+process.tty == original.tty else { throw changed("실행 세션") }
            let thread = UUID(uuidString:candidate.entry.conversationID)
            if current.agent == .codex, let thread {
                guard currentCodexID(current.id, candidate.entry.conversationID) != nil else { throw changed("초기화된 대화") }
                if let directory = identities[current.id]?.codexDirectory {
                    guard thread == directory.id, candidate.entry.cwd == directory.cwd,
                          directory == codexDirectories[current.id],
                          CodexProfileConversationBinding.terminalName(current.terminalTitle, cwd: directory.cwd) ==
                            CodexProfileConversationBinding.terminalName(original.terminalTitle, cwd: directory.cwd)
                    else { throw changed("대화 ID와 작업 폴더") }
                }
            }
            let usedTabTitle = tabTitles[candidate.id] != nil && namedCodexBindings[candidate.id] != nil && !layoutNamedBindings.contains(candidate.id)
            if current.agent == .codex, locatedTTYs.contains(current.tty) || usedTabTitle || profileRevisions[candidate.id] != nil,
               let active = groupMCPIdentity(for:current,home:candidate.entry.providerHome)?.conversationID, active != thread {
                throw AppError.message("\(current.tty)의 MCP 대화 ID와 프로필에서 확인한 대화 ID가 다릅니다. 해당 탭의 대화를 다시 조회해주세요.")
            }
            if let revision = profileRevisions[candidate.id] {
                guard let proof = profileConversations[candidate.id], proof.revision == revision,
                      proof.matches(current, home:candidate.entry.providerHome) else { throw changed("조회한 대화") }
            }
            if let expected = explicitCodexBindings[candidate.id],
               current.codexApprovalBinding.flatMap({ UUID(uuidString:$0.threadID) }) != UUID(uuidString:expected) {
                throw changed("대화 조회에 사용한 승인 연결")
            }
            if let name = namedCodexBindings[candidate.id], !usedTabTitle, !layoutNamedBindings.contains(candidate.id),
               CodexProfileConversationBinding.terminalName(current.terminalTitle,cwd:current.cwd) != name {
                throw changed("대화 제목")
            }
        }
        for index in result.indices where result[index].captureIssue == nil {
            do {
                let candidate = result[index]
                try validate(candidate)
                // The live process and its TTY identify the tab to query on the
                // first capture too. A previous profile is only a layout hint.
                if collectChoices, candidate.canQueryConversation, !candidate.entry.resumesConversation,
                   let session = sessions[candidate.id], remoteCanRead(session) {
                    result[index].pendingConversationLookup = true
                }
            } catch { result[index] = try unresolved(result[index], error.localizedDescription) }
        }
        return result
    }

    public func createPTY(_ object: JSONObject) async throws -> ManagedPTYDescriptor {
        guard !remoteInputStopped else { throw RemoteHTTPError(503, "앱이 종료 중입니다.") }
        guard let id = object["sessionID"] as? String, object["reuse"] as? Bool == true else {
            return try await spawnPTY(object)
        }
        let supplied = object["conversationID"] as? String
        if let supplied, UUID(uuidString: supplied) == nil { throw RemoteHTTPError(400, "올바른 대화 ID를 입력해주세요.") }
        guard let session = sessions[id], session.phase != .ended else {
            if let saved = ptyContinuations[id], supplied == nil || UUID(uuidString: supplied!)?.uuidString == saved.conversation {
                guard let terminal = try? managedPTY.terminal(saved.ptyID) else { throw RemoteHTTPError(410, "이 PTY는 종료됐습니다. 새 터미널을 열어 대화를 다시 선택해주세요.") }
                return terminal.descriptor
            }
            throw RemoteHTTPError(409, "이어갈 CLI 세션을 다시 선택해주세요.")
        }
        if supplied == nil, let owned = ptySessionBindings[id], let terminal = try? managedPTY.terminal(owned) { return terminal.descriptor }
        let reader = processReader
        let live = try await Task.detached { try reader() }.value
        guard live.contains(where: { $0.pid == session.pid && $0.started == session.started && $0.agent == session.agent && "/dev/" + $0.tty == session.tty }) else { throw RemoteHTTPError(409, "원래 CLI 세션이 바뀌었습니다. 목록을 새로고침해주세요.") }
        // /new and /resume can change the conversation without changing the PID.
        // Resolve the live provider identity before reusing a previous fork.
        let observed: String?
        if let supplied { observed = supplied } else { observed = await currentPTYConversation(session, records: live) }
        if let observed, UUID(uuidString: observed) == nil { throw RemoteHTTPError(400, "올바른 대화 ID를 입력해주세요.") }
        let conversation = observed.flatMap { UUID(uuidString: $0)?.uuidString }
        let source = "\(session.id)|\(session.pid)|\(session.started)|\(session.tty)|\(session.agent.rawValue)|\(session.cwd)|\(conversation ?? "picker")"
        if let saved = ptyContinuations[id], source == saved.source {
            guard let terminal = try? managedPTY.terminal(saved.ptyID) else { throw RemoteHTTPError(410, "이 PTY는 종료됐습니다. 새 터미널을 열어 대화를 다시 선택해주세요.") }
            return terminal.descriptor
        }
        if let pending = ptyContinuationTasks[source] { return try await pending.value }
        var verified = object
        if let observed { verified["conversationID"] = observed }
        let request = verified
        let pending = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { throw CancellationError() }
            return try await self.spawnPTY(request)
        }
        ptyContinuationTasks[source] = pending
        defer { ptyContinuationTasks.removeValue(forKey: source) }
        let terminal = try await pending.value
        // Remember that a continuation ended even after its bounded screen is
        // evicted. Selecting the same source must not silently fork again.
        ptyContinuations = ptyContinuations.filter { sessions[$0.key] != nil }
        ptyContinuations[id] = (source, conversation, terminal.ptyID)
        return terminal
    }
    private func currentPTYConversation(_ session: AgentSession, records: [ProcessRecord]) async -> String? {
        if session.agent == .codex {
            let pid = session.pid
            return try? await Task.detached {
                let paths = try ProcessOpenFiles.codexRolloutPaths(pid: pid, expectedStart: session.started)
                return try CodexThreadLocation.locate(paths: paths).threadID
            }.value
        }
        let registryReader = claudeRegistryReader, key = session.id
        let registrations = await Task.detached { registryReader(records).filter { $0.processID == key } }.value
        return registrations.count == 1 ? registrations.first?.conversationID : nil
    }
    private func spawnPTY(_ object: JSONObject) async throws -> ManagedPTYDescriptor {
        guard !remoteInputStopped else { throw RemoteHTTPError(503, "앱이 종료 중입니다.") }
        var cwd = object["cwd"] as? String ?? NSHomeDirectory()
        var program = object["program"] as? String ?? "shell"
        var command: [String]?
        var codexContext:CodexCLIContext?
        if let id = object["sessionID"] as? String {
            guard let session = sessions[id], session.phase != .ended, session.agent != .shell else { throw RemoteHTTPError(409, "이어갈 CLI 세션을 다시 선택해주세요.") }
            let reader = processReader
            let live = try await Task.detached { try reader() }.value
            guard let record = live.first(where: { $0.pid == session.pid && $0.started == session.started && $0.agent == session.agent && "/dev/" + $0.tty == session.tty }) else { throw RemoteHTTPError(409, "원래 CLI 세션이 바뀌었습니다. 목록을 새로고침해주세요.") }
            cwd = session.cwd; program = session.agent.rawValue
            let supplied = object["conversationID"] as? String
            var conversation = supplied ?? (session.agent == .codex ? questionThreadBySession[id] : session.providerID)
            if supplied == nil { conversation = await currentPTYConversation(session, records: live) }
            if let conversation, UUID(uuidString: conversation) == nil { throw RemoteHTTPError(400, "올바른 대화 ID를 입력해주세요.") }
            // Fork the recorded conversation, preserving the original running TUI.
            // Without an exact ID, open the provider's picker; never choose --last.
            if session.agent == .codex {
                let context=try await Task.detached(priority:.utility) {try CodexOfficialExecutable.forSession(record)}.value
                codexContext=context
                command=try context.terminalInvocation(["fork"]+(conversation.map{[$0]} ?? []))
            } else {
                command=[record.executable,"--resume"]+(conversation.map{[$0]} ?? [])+["--fork-session"]
            }
            let fresh = try await Task.detached { try reader() }.value
            guard !remoteInputStopped, fresh.contains(where: { $0.key == record.key && $0.agent == session.agent && "/dev/" + $0.tty == session.tty }), sessions[id]?.pid == session.pid else { throw RemoteHTTPError(409, "원래 CLI가 종료되었거나 바뀌었습니다.") }
        }
        try Task.checkCancellation()
        let manager=managedPTY,launchCwd=cwd,launchProgram=program,launchCommand=command,launchContext=codexContext
        let columns=object["columns"] as? Int ?? 80,rows=object["rows"] as? Int ?? 24
        let creation=Task.detached(priority:.userInitiated) {
            try launchContext?.verifyUnchanged()
            return try manager.create(cwd:launchCwd,program:launchProgram,command:launchCommand,columns:columns,rows:rows,environment:launchContext?.environment)
        }
        let terminal=try await withTaskCancellationHandler(operation:{try await creation.value},onCancel:{creation.cancel()})
        guard !remoteInputStopped,!Task.isCancelled else {
            (try? manager.terminal(terminal.ptyID))?.close();throw CancellationError()
        }
        ptyAutomatic[terminal.ptyID] = object["automatic"] as? Bool == true
        let owned = try managedPTY.terminal(terminal.ptyID), id = terminal.ptyID
        let observer = owned.observeOutput { [weak self, weak owned] in
            guard owned?.isRunning == false else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.remoteInputStopped, self.ptyLifecycleObservers[id] != nil else { return }
                self.finishPTY(id)
            }
        }
        ptyLifecycleObservers[id] = (owned, observer)
        if !owned.isRunning { finishPTY(id) }
        synchronizePTYContainers(); publish()
        Task { [weak self] in await self?.refresh() }
        return terminal
    }
    func validateInputChannel(_ object:JSONObject) throws -> JSONObject {
        guard !remoteInputStopped, let binding = try? RemoteInputBinding(JSONSerialization.data(withJSONObject:object)) else { throw RemoteInputPacket.invalid() }
        if binding.mode == "pty" {
            let terminal = try managedPTY.terminal(binding.values["ptyID"] as! String)
            try terminal.validateInputBinding(streamID:binding.values["streamID"] as! String,client:binding.values["clientID"] as! String,sequence:binding.sequenceBase)
        } else {
            let id = binding.values["sessionID"] as! String, stream = binding.values["streamID"] as! String
            guard let session = sessions[id],session.phase != .ended,let observed = remoteFrames[id],
                  observed.frame.streamID == stream,remoteStreams[id]?.token == stream,remoteStreams[id]?.generation == observed.generation,
                  Date().timeIntervalSince(observed.frame.observedAt) < 10,observed.frame.inputReason == nil,remoteInputReason(session) == nil else {
                throw RemoteHTTPError(409,"원본 터미널의 실시간 연결을 먼저 확인해주세요.")
            }
        }
        return ["accepted":true]
    }
    public func ptyInput(_ object: JSONObject) async throws -> JSONObject {
        guard !remoteInputStopped, let id = object["ptyID"] as? String, let stream = object["streamID"] as? String,
              let client = object["clientID"] as? String, let sequence = object["sequence"] as? Int,
              let encoded = object["data"] as? String, let data = Data(base64Encoded: encoded) else { throw RemoteHTTPError(400, "PTY 연결과 입력 바이트를 지정해주세요.") }
        let terminal = try managedPTY.terminal(id)
        let members = sessions.values.filter { $0.tty == terminal.descriptor.tty && $0.phase != .ended }.map(\.id)
        guard restartTerminalOwners[terminal.descriptor.tty] == nil, !remotePTYInput.contains(id), !members.contains(where: { remoteInputSessions.contains($0) }) else { throw RemoteHTTPError(409, "다른 PTY 입력이 진행 중입니다. 화면을 확인해주세요.") }
        remotePTYInput.insert(id)
        for member in members { remoteInputSessions.insert(member); screens[member]?.scheduledID = nil }
        defer {
            remotePTYInput.remove(id)
            for member in members { remoteInputSessions.remove(member); remoteInputUntil[member] = Date().addingTimeInterval(0.8) }
            Task { [weak self] in try? await Task.sleep(nanoseconds: 810_000_000); await self?.refreshScreenHost(.pty) }
        }
        let deadline = Date().addingTimeInterval(5)
        while members.contains(where: automaticInputBusy), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        guard !remoteInputStopped, !members.contains(where: automaticInputBusy) else { throw RemoteHTTPError(409, "진행 중인 승인 입력이 끝나지 않았습니다. 화면을 확인해주세요.") }
        try await Task.detached { try terminal.input(data, streamID: stream, client: client, sequence: sequence) }.value
        return ["accepted": true, "sequence": sequence]
    }
    public func ptyResize(_ object: JSONObject) throws -> JSONObject {
        guard !remoteInputStopped, let id = object["ptyID"] as? String, let stream = object["streamID"] as? String,
              let client = object["clientID"] as? String, let columns = object["columns"] as? Int, let rows = object["rows"] as? Int else { throw RemoteHTTPError(400, "PTY 연결과 화면 크기를 지정해주세요.") }
        let terminal = try managedPTY.terminal(id)
        try terminal.resize(columns: columns, rows: rows, streamID: stream, client: client)
        for member in sessions.values where member.tty == terminal.descriptor.tty { screens[member.id]?.scheduledID = nil; remoteInputUntil[member.id] = Date().addingTimeInterval(0.8) }
        return ["accepted": true]
    }
    public func ptyClose(_ object: JSONObject) throws -> JSONObject {
        guard let id = object["ptyID"] as? String, let stream = object["streamID"] as? String else { throw RemoteHTTPError(400, "종료할 PTY 연결을 지정해주세요.") }
        let terminal = try managedPTY.terminal(id)
        guard terminal.descriptor.streamID == stream else { throw RemoteHTTPError(409, "PTY 연결이 바뀌었습니다.") }
        terminal.close()
        finishPTY(id)
        return ["accepted": true]
    }
    private func finishPTY(_ id: String) {
        if let observer = ptyLifecycleObservers.removeValue(forKey: id) { observer.terminal.removeOutputObserver(observer.token) }
        for key in ptySessionBindings.keys where ptySessionBindings[key] == id {
            sessions[key]?.setPhase(.ended, detail: "PTY가 종료되었습니다.")
            sessions[key]?.channel = .none; sessions[key]?.automatic = false
            if sessions[key]?.queuedQuestions?.isEmpty == false { invalidateDuplicateQuestionIDs() }
            sessions[key]?.queuedQuestions = []; sessions[key]?.codexQuestionsError = nil
            clearScreen(key, keepRemote: false); capacityStates.removeValue(forKey: key)
        }
        ptyAutomatic[id] = false
        synchronizePTYContainers(); publish()
    }
    func remoteCanRead(_ session: AgentSession) -> Bool {
        guard session.phase != .ended else { return false }
        if let host = ScreenHost(kind: session.terminal) { return screenConnections[host]?.enabled == true && screenConnections[host]?.permissionBlocked != true && !session.tty.isEmpty }
        return session.terminal == .vscode && session.bridgeID != nil && (remoteObservedScreens[session.id] != nil || nativeBridgeBinding(session) != nil)
    }
    public func remoteTmuxObservation(sessionID: String) throws -> TmuxRelayObservation? {
        guard let session = sessions[sessionID], session.terminal == .tmux, remoteCanRead(session) else { return nil }
        return try tmuxRelay.observe(ScreenTarget(tty: session.tty, handle: session.tmuxHandle))
    }
    func usesOrcaSnapshot(_ session: AgentSession) -> Bool { session.terminal == .orca && orcaSnapshotReader != nil }
    func remoteKeys(_ session: AgentSession, terminalInputAvailable inputAvailable: Bool? = nil) -> [String] {
        let basic = ["text", "enter", "escape", "interrupt", "up", "down", "tab"]
        let interactive = ["submit", "characters", "left", "right", "backspace", "delete", "home", "end", "choice"]
        if session.terminal == .terminal {
            return (inputAvailable ?? terminalInputAvailable()) ? basic + interactive + ["message"] : ["text", "submit", "enter"]
        }
        if session.terminal == .tmux { return basic + interactive + ["message"] }
        if usesOrcaSnapshot(session) {
            return ["characters", "enter", "escape", "interrupt", "up", "down", "left", "right", "backspace", "delete", "home", "end", "tab", "choice"]
        }
        if session.terminal == .vscode {
            let registration = session.bridgeID.flatMap { bridges[$0] }?.first { $0["id"] as? String == session.terminalID }
            return basic + ((registration?["remoteInputVersion"] as? Int ?? 0) >= 2 ? interactive.filter { $0 != "choice" || registration?["choiceInput"] as? Bool == true } : [])
        }
        return basic + interactive
    }
    func remoteInputReason(_ session: AgentSession) -> String? {
        if codexAccountInputHeld(session.id) { return Self.codexAccountHoldMessage }
        if !remoteCanRead(session) { return "이 세션의 화면 연결이 없습니다. Mac의 연결 설정에서 터미널을 연결해주세요. 훅으로 받은 질문은 아래에서 답할 수 있습니다." }
        if session.terminal == .vscode {
            let registration = session.bridgeID.flatMap { bridges[$0] }?.first { $0["id"] as? String == session.terminalID }
            if (registration?["remoteInputVersion"] as? Int ?? 0) < 1 { return "Mac에서 AutoApprove Bridge 확장을 업데이트하면 웹에서 입력할 수 있습니다." }
        }
        return nil
    }

    func readRemoteScreen(_ session: AgentSession, host: ScreenHost, adapter: ScreenHostAdapter,
                                  realtime: Bool = false, initial: Bool = false, textOnly: Bool = false, requireFresh: Bool = false, reuseCompletedText: Bool = true) async throws -> RemoteObservedScreen {
        let target = ScreenTarget(tty: session.tty, handle: session.screenHandle)
        let generation = remoteGeneration(session, host: host)
        let compatibleLiveText = realtime && !initial && adapter.presentationScreens == nil && adapter.validationScreens == nil
            && !userInputHasPriority(session.id)
        if !requireFresh, textOnly || compatibleLiveText, [.terminal, .iterm].contains(host) {
            // The first subscription may have returned the monitor frame. Its next live
            // request must advance past that exact observation even within the cache TTL.
            let previous = textObservationFrames[session.id]
            let alreadyPresented = !textOnly && previous?.source == .monitor
                && remoteFrames[session.id]?.frame.observedAt == previous?.date
            let observation = try await observeTerminalText([session], host: host, adapter: adapter, source: .viewer,
                                                           reuseCompleted: reuseCompletedText && !alreadyPresented)
            let matches = observation.snapshot.screens.filter { $0.tty == target.tty }
            guard matches.count == 1, let screen = matches.first,
                  !observation.snapshot.failures.contains(where: { $0.tty == nil || $0.tty == target.tty }),
                  let at = observation.dates[session.id] else {
                throw RemoteHTTPError(503, observation.snapshot.failures.first?.message ?? "원본 터미널 화면을 읽지 못했습니다.")
            }
            return RemoteObservedScreen(raw: screen.contents, generation: generation, observedAt: at,
                                        appearance: textOnly ? nil : screen.appearance?.validated(for: screen.contents),
                                        cursor: textOnly ? nil : screen.cursor?.validated(for: screen.contents),
                                        display: textOnly ? nil : screen.display?.validated())
        }
        if textOnly || requireFresh {
            let snapshot = try await adapter.isolatedRead(host) {
                try RemoteTerminalPerformance.shared.measure(.textRead) { try adapter.readForValidation([target]) }
            }
            try Task.checkCancellation()
            guard let screen = snapshot.screens.first(where: { $0.tty == target.tty }) else {
                throw RemoteHTTPError(503, snapshot.failures.first?.message ?? "원본 터미널의 입력 확인용 텍스트를 읽지 못했습니다.")
            }
            return RemoteObservedScreen(raw: screen.contents, generation: generation, observedAt: Date(),
                                        appearance: nil, cursor: nil, display: nil)
        }
        // A new subscriber still checks permission and the original process.
        // Reuse only a completed live observation within the live cache's own
        // freshness window; never join a slow pending presentation read here.
        if initial, host == .terminal, !userInputHasPriority(session.id),
           let pending=remoteScreenReads[session.id],pending.target==target,pending.generation==generation,
           !pending.task.isCancelled,let at=pending.observedAt,
           (0..<0.18).contains(Date().timeIntervalSince(at)),
           pending.sourceRevision==remoteTerminalChanges[session.id]?.revision {
            let verifier=remoteProcessVerifier
            let verified=try await Task.detached(priority:.userInitiated) {
                try RemoteTerminalPerformance.shared.measure(.identity) {try verifier(session)}
            }.value
            guard verified,!remoteInputStopped,let current=sessions[session.id],current.phase != .ended,
                  remoteGeneration(current,host:host)==generation,remoteCanRead(current) else {
                throw RemoteHTTPError(409,"원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.")
            }
            let observed=try await pending.task.value
            try Task.checkCancellation()
            guard !remoteInputStopped,let latest=sessions[session.id],latest.phase != .ended,
                  remoteGeneration(latest,host:host)==generation,remoteCanRead(latest) else {
                throw RemoteHTTPError(409,"원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.")
            }
            if remoteScreenReads[session.id]?.token==pending.token,pending.observedAt==at,
               !userInputHasPriority(session.id),(0..<0.18).contains(Date().timeIntervalSince(at)),
               pending.sourceRevision==remoteTerminalChanges[session.id]?.revision {
                RemoteTerminalPerformance.shared.increment(.initialLiveCacheHits)
                return observed
            }
        }
        // The monitor already read this exact original process. Only the first
        // subscription can use it, with its real timestamp; later frames and
        // input-triggered reads retain the tighter live-read cache.
        if initial, !userInputHasPriority(session.id), [.terminal, .iterm].contains(host),
           let observed = remoteMonitorFrames[session.id], observed.generation == generation,
           (0..<2).contains(Date().timeIntervalSince(observed.observedAt)) {
            let verifier = remoteProcessVerifier
            let verified = try await Task.detached(priority:.userInitiated) {
                try RemoteTerminalPerformance.shared.measure(.identity) { try verifier(session) }
            }.value
            guard verified, let current = sessions[session.id], current.phase != .ended,
                  remoteGeneration(current, host: host) == generation, remoteCanRead(current),
                  remoteMonitorFrames[session.id]?.generation == generation else {
                throw RemoteHTTPError(409, "원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.")
            }
            return observed
        }
        let verifier = remoteProcessVerifier
        func read(using reader: @escaping @Sendable ([ScreenTarget]) throws -> TerminalSnapshot,
                  stage: RemoteTerminalPerformance.Stage, verifyOriginal: Bool = false) -> Task<RemoteObservedScreen,Error> {
            Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                if verifyOriginal, try !RemoteTerminalPerformance.shared.measure(.identity,{try verifier(session)}) {
                    throw RemoteHTTPError(409,"원본 터미널 연결이 바뀌었습니다. 다시 연결해주세요.")
                }
                return try await adapter.isolatedRead(host) {
                try RemoteTerminalPerformance.shared.measure(stage) {
                try Task.checkCancellation()
                let snapshot: TerminalSnapshot
                do { snapshot = try reader([target]) }
                catch let error as TerminalAdapterError { throw error }
                catch let error as RemoteHTTPError { throw error }
                catch is CancellationError { throw CancellationError() }
                catch {
                    throw RemoteHTTPError(503, "원본 터미널 화면을 일시적으로 읽지 못했습니다. 같은 세션에 다시 연결합니다.")
                }
                guard let screen = snapshot.screens.first(where: { $0.tty == target.tty }) else {
                    throw RemoteHTTPError(503, snapshot.failures.first?.message ?? "원본 터미널 화면을 일시적으로 읽지 못했습니다. 같은 세션에 다시 연결합니다.")
                }
                return RemoteObservedScreen(raw: screen.contents, generation: generation, observedAt: Date(), appearance: screen.appearance?.validated(for: screen.contents), cursor: screen.cursor?.validated(for: screen.contents), display: screen.display?.validated())
                }
                }
            }
        }
        // A cold text subscription must not wait for JXA/Accessibility cursor
        // collection or join another viewer's slow presentation read. Read the
        // current text directly, then let the live stream obtain presentation.
        // Keeping this out of the live cache also prevents suppressing that read.
        if initial, host == .terminal, adapter.presentationScreens != nil, !userInputHasPriority(session.id) {
            let waiter = UUID(), pending: RemoteScreenRead
            if let existing = remoteInitialReads[session.id], existing.read.target == target,
               existing.read.generation == generation, !existing.read.task.isCancelled {
                pending = existing.read; remoteInitialReads[session.id]?.waiters.insert(waiter)
                RemoteTerminalPerformance.shared.increment(.sharedInitialReads)
            } else {
                cancelRemoteInitialRead(session.id)
                pending = RemoteScreenRead(token:UUID(),target:target,generation:generation,
                    task:read(using:adapter.initialScreens ?? adapter.screens,stage:.textRead,verifyOriginal:true))
                remoteInitialReads[session.id] = RemoteInitialRead(read:pending,waiters:[waiter])
                RemoteTerminalPerformance.shared.increment(.initialReads)
            }
            defer { releaseRemoteInitialRead(session.id,token:pending.token,waiter:waiter) }
            do {
                let observed = try await withTaskCancellationHandler(operation:{try await pending.task.value},onCancel:{
                    Task { @MainActor [weak self] in self?.releaseRemoteInitialRead(session.id,token:pending.token,waiter:waiter) }
                })
                if remoteInitialReads[session.id]?.read.token == pending.token { remoteInitialReads[session.id]?.read.observedAt = observed.observedAt }
                try Task.checkCancellation()
                guard remoteInitialReads[session.id]?.read.token == pending.token, !remoteInputStopped,
                      let current = sessions[session.id], remoteGeneration(current,host:host) == generation, remoteCanRead(current) else {
                    throw initialReadChangeError(sessionID:session.id,host:host,generation:generation)
                }
                return observed
            } catch {
                try Task.checkCancellation()
                guard remoteInitialReads[session.id]?.read.token == pending.token else {
                    throw initialReadChangeError(sessionID:session.id,host:host,generation:generation)
                }
                throw error
            }
        }
        let pending: RemoteScreenRead
        let cacheAge: TimeInterval = remoteUserInputHasPriority(session.id) ? 0.12 : realtime ? 0.18 : Self.remoteReadCacheLifetime
        let sourceRevision = host == .tmux ? tmuxRelay.sourceRevision(target) : remoteTerminalChanges[session.id]?.revision
        if let existing = remoteScreenReads[session.id], existing.target == target, existing.generation == generation,
           existing.observedAt.map({ existing.sourceRevision == sourceRevision && Date().timeIntervalSince($0) < cacheAge }) ?? true {
            pending = existing
        } else {
            let task = read(using:adapter.presentationScreens ?? adapter.screens,
                stage:adapter.presentationScreens == nil ? .textRead : .presentationRead)
            pending = RemoteScreenRead(token: UUID(), target: target, generation: generation, task: task)
            pending.sourceRevision = sourceRevision
            remoteScreenReads[session.id] = pending
        }
        pending.activeReaders += 1
        defer { pending.activeReaders -= 1 }
        do {
            let observed = try await pending.task.value
            guard remoteScreenReads[session.id]?.token == pending.token else {
                throw RemoteHTTPError(409, "화면 연결이나 입력 상태가 바뀌었습니다. 최신 화면을 다시 확인해주세요.", diagnostics:["failureKind":"observationChanged"])
            }
            remoteScreenReads[session.id]?.observedAt = observed.observedAt
            return observed
        } catch {
            if remoteScreenReads[session.id]?.token == pending.token { remoteScreenReads.removeValue(forKey: session.id) }
            throw error
        }
    }

    nonisolated static func validateOrcaSnapshot(_ snapshot: OrcaTerminalSnapshot) throws {
        guard [snapshot.runtimeID, snapshot.ptyID, snapshot.incarnationID].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }),
              snapshot.ownerPID > 0, snapshot.sequence >= 0, Date().timeIntervalSince(snapshot.observedAt) < 10,
              snapshot.observedAt.timeIntervalSinceNow <= 1 else {
            throw OrcaTerminalStreamError.unavailable("현재 원본 세션의 식별자나 관찰 시간을 확인하지 못했습니다.")
        }
    }
    nonisolated private static func orcaOwner(_ pid: Int32, tty: String, records: [ProcessRecord]) throws -> ProcessRecord {
        let name = tty.replacingOccurrences(of: "/dev/", with: "")
        guard let owner = records.first(where: { $0.pid == pid && $0.tty == name }) else {
            throw OrcaTerminalStreamError.unavailable("데몬의 원래 PTY 소유 프로세스가 선택한 CLI의 TTY와 다릅니다. 다른 터미널은 공유하지 않습니다.")
        }
        return owner
    }
    func readOrcaScreen(_ session: AgentSession, realtime: Bool) async throws -> RemoteObservedScreen {
        guard let reader = orcaSnapshotReader, let handle = session.orcaHandle else {
            throw OrcaTerminalStreamError.unavailable("원래 터미널 핸들을 확인하지 못했습니다.")
        }
        let target = ScreenTarget(tty: session.tty, handle: handle)
        let targetGeneration = remoteGeneration(session, host: .orca), generation = targetGeneration + ":ansi"
        let cacheAge: TimeInterval = remoteUserInputHasPriority(session.id) ? 0.12 : realtime ? 0.18 : Self.remoteReadCacheLifetime
        let pending: RemoteScreenRead
        if let existing = remoteScreenReads[session.id], existing.target == target, existing.generation == generation,
           existing.observedAt.map({ Date().timeIntervalSince($0) < cacheAge }) ?? true {
            pending = existing
        } else {
            let identity = nativeIdentity(session), tty = session.tty, recordReader = processReader
            let pid = session.pid, started = session.started, agent = session.agent.rawValue
            let task = Task.detached(priority: .userInitiated) {
                guard try identity() else { throw RemoteHTTPError(409, "원래 Orca CLI의 PID 또는 TTY가 바뀌었습니다. 목록을 새로고침해주세요.") }
                let snapshot = try await reader(handle)
                try Task.checkCancellation(); try Self.validateOrcaSnapshot(snapshot)
                let owner = try Self.orcaOwner(snapshot.ownerPID, tty: tty, records: recordReader())
                let rendered = try OriginalTerminalScreen.render(ansi: snapshot.ansi, columns: snapshot.columns, rows: snapshot.rows, tty: tty)
                let after = try recordReader()
                let currentOwner = try Self.orcaOwner(snapshot.ownerPID, tty: tty, records: after)
                guard currentOwner.key == owner.key else { throw OrcaTerminalStreamError.unavailable("화면을 읽는 동안 원래 PTY 소유 프로세스가 바뀌었습니다.") }
                guard after.contains(where: { $0.pid == pid && $0.started == started && "/dev/" + $0.tty == tty && $0.agent?.rawValue == agent && $0.isForeground }) else { throw RemoteHTTPError(409, "화면을 읽는 동안 원래 Orca CLI가 종료되거나 바뀌었습니다.") }
                let binding = RemoteOrcaBinding(snapshot)
                return RemoteObservedScreen(raw: rendered.contents, generation: generation + ":" + binding.token,
                    observedAt: snapshot.observedAt, appearance: rendered.appearance, cursor: rendered.cursor, orcaBinding: binding)
            }
            pending = RemoteScreenRead(token: UUID(), target: target, generation: generation, task: task)
            remoteScreenReads[session.id] = pending
        }
        pending.activeReaders += 1
        defer { pending.activeReaders -= 1 }
        do {
            let observed = try await pending.task.value; try Task.checkCancellation()
            guard remoteScreenReads[session.id]?.token == pending.token else {
                throw RemoteHTTPError(409, "원래 Orca 화면 연결이 바뀌었습니다. 다시 연결해주세요.")
            }
            guard let binding = observed.orcaBinding else { throw OrcaTerminalStreamError.unavailable("원래 PTY의 세대를 확인하지 못했습니다.") }
            if let original = remoteOrcaBindings[session.id], original.targetGeneration == targetGeneration, original.binding != binding {
                throw OrcaTerminalStreamError.unavailable("같은 핸들의 PTY 세대가 바뀌어 다른 터미널 화면을 공유하지 않습니다. Mac에서 원래 CLI를 확인해주세요.")
            }
            remoteOrcaBindings[session.id] = (targetGeneration, binding)
            remoteScreenReads[session.id]?.observedAt = observed.observedAt
            return observed
        } catch {
            if remoteScreenReads[session.id]?.token == pending.token { remoteScreenReads.removeValue(forKey: session.id) }
            throw error
        }
    }

    struct GroupStatusIdentity {
        let session: AgentSession
        let conversationID: String
        let home: String?
        var contradictedRollout: UUID? = nil
        var terminalName: String? = nil
        var fromMCP = false

        func matchesTitle(_ current: AgentSession) -> Bool {
            terminalName == nil || current.terminalTitle == session.terminalTitle ||
                CodexProfileConversationBinding.terminalName(current.terminalTitle, cwd: current.cwd) == terminalName
        }

        func matches(_ current: AgentSession, home observedHome: String?) -> Bool {
            session.id == current.id && session.agent == current.agent && session.pid == current.pid &&
                session.started == current.started && session.tty == current.tty && session.cwd == current.cwd &&
                (observedHome == nil || home == nil || observedHome == home)
        }
    }
    var invalidatedGroupConversationIDs: [String: Set<UUID>] = [:]
    var mailboxIdentityRetryAfter: [String: Date] = [:]
    var groupStatusIdentities: [String: GroupStatusIdentity] = [:]
    struct GroupMCPIdentity {
        let pid: Int32
        let started: String
        let runtimeID: String
        let tty: String
        let cwd: String
        let home: String
        let conversationID: UUID?
        let observedAt: TimeInterval
        let receivedAt: Date
    }
    struct AgyHookGuardState: Equatable, Codable {
        static let unknownOwner = "*"
        /// Per-callID set of owning session keys (`agent.key`); `unknownOwner` preserves legacy unknown ownership.
        var guardedCalls: [String: Set<String>] = [:]
        /// Set of owning session keys holding an ID-less until-idle guard (`unknownOwner` for legacy unknown ownership).
        var guardedUntilIdleOwners: Set<String> = []
        var isActive: Bool { !guardedUntilIdleOwners.isEmpty || !guardedCalls.isEmpty }

        init(
            guardedCallIDs: Set<String> = [],
            guardedUntilIdle: Bool = false,
            guardedCalls: [String: Set<String>]? = nil,
            guardedUntilIdleOwners: Set<String>? = nil
        ) {
            if let guardedCalls {
                self.guardedCalls = guardedCalls
            } else {
                var mapped: [String: Set<String>] = [:]
                for id in guardedCallIDs { mapped[id] = [Self.unknownOwner] }
                self.guardedCalls = mapped
            }
            if let guardedUntilIdleOwners {
                self.guardedUntilIdleOwners = guardedUntilIdleOwners
            } else {
                self.guardedUntilIdleOwners = guardedUntilIdle ? [Self.unknownOwner] : []
            }
        }

        enum CodingKeys: String, CodingKey {
            case guardedCalls, guardedUntilIdleOwners
            case guardedCallIDs, guardedUntilIdle, guardedCallOwners
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let modernCalls = try c.decodeIfPresent([String: Set<String>].self, forKey: .guardedCalls) {
                var normalized: [String: Set<String>] = [:]
                for (id, owners) in modernCalls {
                    normalized[id] = owners.isEmpty ? [Self.unknownOwner] : owners
                }
                guardedCalls = normalized
            } else {
                let legacyIDs = try c.decodeIfPresent(Set<String>.self, forKey: .guardedCallIDs) ?? []
                let legacyOwners = try c.decodeIfPresent([String: String].self, forKey: .guardedCallOwners) ?? [:]
                var mapped: [String: Set<String>] = [:]
                for id in legacyIDs {
                    if let owner = legacyOwners[id], !owner.isEmpty {
                        mapped[id] = [owner]
                    } else {
                        mapped[id] = [Self.unknownOwner]
                    }
                }
                guardedCalls = mapped
            }
            let decodedIdleOwners = try c.decodeIfPresent(Set<String>.self, forKey: .guardedUntilIdleOwners) ?? []
            let legacyIdle = try c.decodeIfPresent(Bool.self, forKey: .guardedUntilIdle) ?? false
            if legacyIdle && decodedIdleOwners.isEmpty {
                guardedUntilIdleOwners = [Self.unknownOwner]
            } else {
                guardedUntilIdleOwners = decodedIdleOwners
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(guardedCalls, forKey: .guardedCalls)
            try c.encode(guardedUntilIdleOwners, forKey: .guardedUntilIdleOwners)
        }

        mutating func addCallGuard(_ callID: String, owner: String) {
            guardedCalls[callID, default: []].insert(owner)
        }

        mutating func addUntilIdleGuard(owner: String) {
            guardedUntilIdleOwners.insert(owner)
        }

        mutating func merge(_ other: AgyHookGuardState) {
            for (callID, owners) in other.guardedCalls {
                guardedCalls[callID, default: []].formUnion(owners)
            }
            guardedUntilIdleOwners.formUnion(other.guardedUntilIdleOwners)
        }

        /// Removes `callID` ownership only for the matching sender PID (or previously ended PIDs when a
        /// resumed process delivers completion), never removing another live sibling PID's or unknown legacy ownership.
        mutating func clearCallGuard(_ callID: String, owner: String, endedOwners: Set<String>) {
            guard var owners = guardedCalls[callID] else { return }
            owners.remove(owner)
            for ended in endedOwners where ended != Self.unknownOwner {
                owners.remove(ended)
            }
            if owners.isEmpty {
                guardedCalls.removeValue(forKey: callID)
            } else {
                guardedCalls[callID] = owners
            }
        }

        /// Removes only guards owned by `ownerKey`, preserving sibling PID guards AND legacy unknown-owner guards.
        mutating func clearGuardsOwned(by ownerKey: String) {
            guard ownerKey != Self.unknownOwner else { return }
            for callID in Array(guardedCalls.keys) {
                guard var owners = guardedCalls[callID] else { continue }
                owners.remove(ownerKey)
                if owners.isEmpty {
                    guardedCalls.removeValue(forKey: callID)
                } else {
                    guardedCalls[callID] = owners
                }
            }
            guardedUntilIdleOwners.remove(ownerKey)
        }
    }
    struct AgyState {
        let revision = UUID()
        let conversationId: String
        let isIdle: Bool
        let modelName: String?
        let modelRecordedAt: Date?
        let observedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    }
    var agyEvents: [String: AgyState] = [:]
    /// Per-conversation unresolved hook guards; persisted across restarts and preserved across process discovery gaps.
    var agyHookGuards: [String: AgyHookGuardState] = [:] {
        didSet { syncAgyGuardedConversations() }
    }
    private enum AgyReservationState: Equatable {
        case inFlight(UUID)
        case delivered
        case uncertain
    }
    /// Per-session map of `requestIdentity -> reservation state`.
    private var agyScreenReservations: [String: [String: AgyReservationState]] = [:]
    /// Completed `agy` request receipts (bounded FIFO) after verified step/turn completion.
    private var agyApprovalReceipts: [String] = []
    /// Unconfirmed/in-flight/uncertain `agy` request receipts; NEVER evicted by count trimming.
    private var agyUnconfirmedReceipts: Set<String> = []
    private final class AgyGlobalHold: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        var isHeld: Bool { lock.withLock { held } }
        func set(_ value: Bool) { lock.withLock { held = value } }
    }
    private final class AgyConversationGuardSet: @unchecked Sendable {
        private let lock = NSLock()
        private var conversations: Set<String> = []
        func replace(with next: Set<String>) { lock.withLock { conversations = next } }
        func contains(_ conversation: String) -> Bool { lock.withLock { conversations.contains(conversation.lowercased()) } }
    }
    private enum AgyOwnerLockError: Error { case busy }
    private final class AgyOwnerLock: @unchecked Sendable {
        enum AcquireResult {
            case acquired
            case alreadyOwned
            case ioError(Int32)
        }
        enum OwnerSlotState: Equatable, Sendable {
            case clean
            case active(token: String)
            case dirtyOrForeign
            case pathLostOrReplaced
            case ioError(Int32)
        }
        private static let slotSize = 64
        private static let cleanHeader = Array("clean\n".utf8)
        private static let dirtyHeader = Array("dirty\n".utf8)
        private static let activePrefix = Array("active:".utf8)
        private static let cleanSlot: [UInt8] = Array(("clean\n" + String(repeating: " ", count: 58)).utf8)
        private static let dirtySlot: [UInt8] = Array(("dirty\n" + String(repeating: " ", count: 58)).utf8)
        private let lock = NSLock()
        private var fd: Int32 = -1

        private static func openRegularNonBlocking(at path: String, flags: Int32, mode: mode_t = 0) -> (fd: Int32, err: Int32) {
            var preSt = stat()
            if lstat(path, &preSt) == 0 {
                guard (preSt.st_mode & S_IFMT) == S_IFREG else { return (-1, EFTYPE) }
            } else if errno != ENOENT {
                return (-1, errno)
            }
            let opened = open(path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
            guard opened >= 0 else { return (-1, errno) }
            var fdSt = stat()
            guard fstat(opened, &fdSt) == 0 else {
                let err = errno
                _ = Darwin.close(opened)
                return (-1, err)
            }
            guard (fdSt.st_mode & S_IFMT) == S_IFREG else {
                _ = Darwin.close(opened)
                return (-1, EFTYPE)
            }
            return (opened, 0)
        }

        private static func activeSlot(token: String) -> [UInt8]? {
            let raw = Array("active:\(token)\n".utf8)
            guard raw.count <= slotSize else { return nil }
            return raw + Array(repeating: UInt8(ascii: " "), count: slotSize - raw.count)
        }

        private static func parseSlot(_ bytes: [UInt8]) -> OwnerSlotState {
            if bytes.isEmpty { return .clean }
            if bytes.count >= cleanHeader.count && Array(bytes.prefix(cleanHeader.count)) == cleanHeader {
                return .clean
            }
            if bytes.count > activePrefix.count && Array(bytes.prefix(activePrefix.count)) == activePrefix,
               let nl = bytes[activePrefix.count...].firstIndex(of: 0x0A),
               let token = String(bytes: bytes[activePrefix.count..<nl], encoding: .utf8),
               UUID(uuidString: token) != nil {
                return .active(token: token)
            }
            return .dirtyOrForeign
        }

        private static func readSlot(from targetFD: Int32) -> OwnerSlotState {
            var buf = [UInt8](repeating: 0, count: slotSize)
            var n: Int = -1
            buf.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                repeat { n = pread(targetFD, base, slotSize, 0) } while n < 0 && errno == EINTR
            }
            if n < 0 { return .ioError(errno) }
            return parseSlot(Array(buf.prefix(n)))
        }

        private static func writeAll(_ bytes: [UInt8], atOffset startOffset: off_t, to targetFD: Int32) -> Bool {
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return false }
                var offset = 0
                while offset < bytes.count {
                    let n = pwrite(targetFD, base.advanced(by: offset), bytes.count - offset, startOffset + off_t(offset))
                    if n <= 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += n
                }
                return true
            }
        }

        static func readSlotStateStateless(in directory: URL) -> OwnerSlotState {
            let lockURL = directory.appendingPathComponent(".agy-owner.lock")
            var st = stat()
            if lstat(lockURL.path, &st) != 0 {
                return errno == ENOENT ? .clean : .ioError(errno)
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else { return .dirtyOrForeign }
            if st.st_size == 0 { return .clean }
            // Opening a separate read-only fd and closing it does NOT affect flock(2) locks
            // held on other open file descriptions in this process.
            let opened = openRegularNonBlocking(at: lockURL.path, flags: O_RDONLY)
            guard opened.fd >= 0 else {
                return opened.err == EFTYPE ? .dirtyOrForeign : .ioError(opened.err)
            }
            defer { _ = Darwin.close(opened.fd) }
            return readSlot(from: opened.fd)
        }

        func readSlotState(in directory: URL) -> OwnerSlotState {
            let openFD = lock.withLock { fd }
            guard openFD >= 0 else {
                return Self.readSlotStateStateless(in: directory)
            }
            var fdSt = stat()
            guard fstat(openFD, &fdSt) == 0 else { return .ioError(errno) }
            let lockURL = directory.appendingPathComponent(".agy-owner.lock")
            var pathSt = stat()
            if lstat(lockURL.path, &pathSt) != 0 {
                return errno == ENOENT ? .pathLostOrReplaced : .ioError(errno)
            }
            guard (pathSt.st_mode & S_IFMT) == S_IFREG,
                  pathSt.st_dev == fdSt.st_dev,
                  pathSt.st_ino == fdSt.st_ino else {
                return .pathLostOrReplaced
            }
            return Self.readSlot(from: openFD)
        }

        /// The ONLY call site in the entire codebase that acquires `LOCK_EX` on `.agy-owner.lock`
        /// (invoked strictly by `ApprovalEngine.start()`). Always uses `lstat` + `O_NONBLOCK` + `fstat(S_IFREG)`
        /// so a FIFO or special file at `.agy-owner.lock` can never block app startup.
        func acquire(in directory: URL) -> AcquireResult {
            lock.withLock {
                if fd >= 0 { return .acquired }
                let lockURL = directory.appendingPathComponent(".agy-owner.lock")
                let opened = Self.openRegularNonBlocking(at: lockURL.path, flags: O_RDWR | O_CREAT, mode: 0o600)
                guard opened.fd >= 0 else { return .ioError(opened.err) }
                let newFD = opened.fd
                func tryExclusive(_ targetFD: Int32) -> Int32 {
                    var rc: Int32
                    repeat { rc = flock(targetFD, LOCK_EX | LOCK_NB) } while rc != 0 && errno == EINTR
                    return rc == 0 ? 0 : errno
                }
                var err = tryExclusive(newFD)
                if err == EWOULDBLOCK || err == EAGAIN {
                    // Distinguish a live running app (`LOCK_EX`) from a brief temporary pre-start worker (`LOCK_SH`):
                    // if `LOCK_SH | LOCK_NB` also fails with EWOULDBLOCK/EAGAIN, a real running app owns the directory.
                    // If `LOCK_SH | LOCK_NB` succeeds, only temporary shared holder(s) exist — yield briefly and retry
                    // `LOCK_EX | LOCK_NB`, falling back to `.ioError` (isolating failure to agy) instead of `.alreadyOwned`.
                    for _ in 0..<50 {
                        var shRC: Int32
                        repeat { shRC = flock(newFD, LOCK_SH | LOCK_NB) } while shRC != 0 && errno == EINTR
                        if shRC != 0 {
                            let shErr = errno
                            _ = Darwin.close(newFD)
                            if shErr == EWOULDBLOCK || shErr == EAGAIN { return .alreadyOwned }
                            return .ioError(shErr)
                        }
                        _ = flock(newFD, LOCK_UN)
                        usleep(10_000)
                        err = tryExclusive(newFD)
                        if err == 0 { break }
                        if err != EWOULDBLOCK && err != EAGAIN {
                            _ = Darwin.close(newFD)
                            return .ioError(err)
                        }
                    }
                    if err != 0 {
                        _ = Darwin.close(newFD)
                        return .ioError(err)
                    }
                } else if err != 0 {
                    _ = Darwin.close(newFD)
                    return .ioError(err)
                }
                fd = newFD
                return .acquired
            }
        }

        func markActive(token: String) -> Bool {
            lock.withLock {
                guard fd >= 0, let slot = Self.activeSlot(token: token) else { return false }
                return Self.writeAll(slot, atOffset: 0, to: fd) && fsync(fd) == 0
            }
        }

        private static func fdMatchesLivePath(_ openFD: Int32, in directory: URL) -> Bool {
            var fdSt = stat()
            var pathSt = stat()
            let lockURL = directory.appendingPathComponent(".agy-owner.lock")
            return fstat(openFD, &fdSt) == 0 &&
                lstat(lockURL.path, &pathSt) == 0 &&
                (pathSt.st_mode & S_IFMT) == S_IFREG &&
                pathSt.st_dev == fdSt.st_dev &&
                pathSt.st_ino == fdSt.st_ino
        }

        func isHeldAtLivePath(in directory: URL) -> Bool {
            lock.withLock { fd >= 0 && Self.fdMatchesLivePath(fd, in: directory) }
        }

        func isLiveActiveSlot(in directory: URL, token: String) -> Bool {
            lock.withLock {
                guard fd >= 0, Self.fdMatchesLivePath(fd, in: directory) else { return false }
                guard case .active(let current) = Self.readSlot(from: fd), current == token else { return false }
                return true
            }
        }

        func markCleanIfActive(in directory: URL, token: String) -> Bool {
            lock.withLock {
                guard fd >= 0, Self.fdMatchesLivePath(fd, in: directory) else { return false }
                guard case .active(let current) = Self.readSlot(from: fd), current == token else { return false }
                return Self.writeAll(Self.cleanSlot, atOffset: 0, to: fd) && fsync(fd) == 0
            }
        }

        /// Executes `body` while `.agy-owner.lock` is held (`LOCK_EX` if owned at the live path by `start()`,
        /// otherwise a temporary non-blocking `LOCK_SH` on the live path that still yields immediately with
        /// `AgyOwnerLockError.busy` when another live running app holds `LOCK_EX`, without ever blocking app
        /// `start()` as `.alreadyOwned`). Always uses `lstat` + `O_NONBLOCK` + `fstat(S_IFREG)` so FIFOs/special
        /// files never block startup. Mutual exclusion among all agy persistence writers is enforced by
        /// `.agy-persistence.lock` (`LOCK_EX`).
        func withOwnership<T>(in directory: URL, readOnly: Bool = false, _ body: () throws -> T) throws -> T {
            let alreadyHeldAtLivePath = lock.withLock { fd >= 0 && Self.fdMatchesLivePath(fd, in: directory) }
            if alreadyHeldAtLivePath {
                return try body()
            }
            let lockURL = directory.appendingPathComponent(".agy-owner.lock")
            let opened: (fd: Int32, err: Int32)
            if readOnly {
                opened = Self.openRegularNonBlocking(at: lockURL.path, flags: O_RDONLY)
                if opened.fd < 0 {
                    if opened.err == ENOENT { return try body() }
                    throw AppError.message("agy 소유자 잠금 파일을 열지 못했습니다.")
                }
            } else {
                opened = Self.openRegularNonBlocking(at: lockURL.path, flags: O_RDWR | O_CREAT, mode: 0o600)
                guard opened.fd >= 0 else {
                    throw AppError.message("agy 소유자 잠금 파일을 열지 못했습니다.")
                }
            }
            let tempFD = opened.fd
            defer { _ = Darwin.close(tempFD) }
            var rc: Int32
            repeat { rc = flock(tempFD, LOCK_SH | LOCK_NB) } while rc != 0 && errno == EINTR
            if rc != 0 {
                if errno == EWOULDBLOCK || errno == EAGAIN { throw AgyOwnerLockError.busy }
                throw AppError.message("agy 소유자 잠금을 획득하지 못했습니다.")
            }
            defer { _ = flock(tempFD, LOCK_UN) }
            return try body()
        }

        /// Overwrites the 64-byte state slot in `.agy-owner.lock` with `"dirty\n"` ONLY using THIS instance's
        /// already-open `O_RDWR` descriptor `fd` (NEVER opening a temporary `LOCK_EX` descriptor!).
        /// Returns `true` ONLY if `pwrite+fsync` succeeded AND `lstat` confirms `fd` still matches the live
        /// `.agy-owner.lock` path (so writing to an unlinked/replaced inode never masks creating `agy-hook-guard-unsaved`).
        func markDirtyInPlace(in directory: URL) -> Bool {
            let openFD = lock.withLock { fd }
            guard openFD >= 0 else { return false }
            let wrote = Self.writeAll(Self.dirtySlot, atOffset: 0, to: openFD) && fsync(openFD) == 0
            guard wrote else { return false }
            var fdSt = stat()
            var pathSt = stat()
            let lockURL = directory.appendingPathComponent(".agy-owner.lock")
            return fstat(openFD, &fdSt) == 0 &&
                lstat(lockURL.path, &pathSt) == 0 &&
                (pathSt.st_mode & S_IFMT) == S_IFREG &&
                pathSt.st_dev == fdSt.st_dev &&
                pathSt.st_ino == fdSt.st_ino
        }

        func release() {
            lock.withLock {
                guard fd >= 0 else { return }
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
                fd = -1
            }
        }
        deinit { release() }
    }
    private struct AgyPersistedTag: Equatable, Sendable {
        let storeID: String
        let writeNonce: String
        let digest: String
        let fileDev: UInt64
        let fileIno: UInt64
        var fileIdentity: (dev: UInt64, ino: UInt64) { (fileDev, fileIno) }
    }
    private final class AgyUnsealedStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var state: AgyPersistedTag?
        func get() -> AgyPersistedTag? { lock.withLock { state } }
        func set(_ value: AgyPersistedTag?) { lock.withLock { state = value } }
    }
    private enum AgyFileLockError: Error { case busy }
    private enum AgyPersistenceConflictError: LocalizedError {
        case externalUpdate
        var errorDescription: String? { "다른 인스턴스가 agy 영속 상태를 갱신했습니다." }
    }
    /// Set if stored `agy` receipts or hook guards failed to read/decode/seal-check on startup; forces fail-closed manual review.
    private var agyReceiptStoreCorrupted = false
    /// Set if persisting `agy` receipts or hook guards failed; forces fail-closed manual review across all agy sessions and retries off-MainActor with backoff.
    private var agyPersistenceDirty = false
    /// Set during `init` or `start` if another process held `.agy-owner.lock`/`.agy-persistence.lock` or SQLite was busy; retries with backoff without sticky false corruption.
    private var agyInitReadWasContended = false
    private var agyHookGuardsInitialized = false
    private var agyLastKnownCleanSeal: AgyPersistedTag?
    private enum AgyPendingInitGuardOp {
        case addCall(conversation: String, callID: String, owner: String)
        case addUntilIdle(conversation: String, owner: String)
        case clearCall(conversation: String, callID: String, owner: String, endedOwnersSnapshot: Set<String>)
        case clearOwnerIdle(conversation: String, owner: String)
    }
    private static let agyPendingInitGuardOpsLimit = 512
    private static let agyPendingInitGuardOpsOwnerLimit = 2048
    private let agyUnsealedStateBox = AgyUnsealedStateBox()
    private var agyRestoredGuardSnapshots: [String: AgyHookGuardState] = [:]
    private var agyPendingInitGuardOps: [AgyPendingInitGuardOp] = []
    private var agyPendingInitGuardOpsOwnerCount = 0
    private var agyInitPendingSentinelToken: String?
    private var agyOwnerRunToken: String?
    private var agyOwnerLockBroken = false
    private var agyLastOwnActiveToken: String?
    private var agyDurableInvalidationConfirmed = false
    private var agyPendingDurableInvalidation = false
    private var agyPendingDurableInvalidationPayload = "invalidation\n"
    private var agyDurableInvalidationTask: Task<Void, Never>?
    private var agyOnlineRiskyConversations: Set<String> = []
    private var agyGuardRevisions: [String: UInt64] = [:]
    private static let endedAgySessionUptimesLimit = 1_024
    private static let endedAgySessionRetentionSeconds: TimeInterval = 60
    private var endedAgySessionKeys: Set<String> = []
    private var endedAgySessionUptimes: [String: TimeInterval] = [:]
    private var endedAgyEvictionWatermark: TimeInterval = 0
    private var activeDiscoverySnapshotUptimes: [UUID: TimeInterval] = [:]
    package var agyEndedSessionUptimeCount: Int { endedAgySessionUptimes.count }
    package var agyEndedSessionKeyCount: Int { endedAgySessionKeys.count }
    package var agyTrackedMetadataCounts: (cleanSessions: Int, onlineRisky: Int, guardRevisions: Int) {
        (agyObservedCleanSessions.count, agyOnlineRiskyConversations.count, agyGuardRevisions.count)
    }
    private var agySessionObservedUptime: [String: TimeInterval] = [:]
    private var agyConversationObservedUptime: [String: TimeInterval] = [:]
    private var agyKnownProcessRecords: [String: (record: ProcessRecord, observedUptime: TimeInterval)] = [:]
    private var agyDiscoveredConversations: [String: String] = [:]
    private var agyDiscoveryObserved = false
    private var agyPersistenceRevision: UInt64 = 0
    private var agyPersistenceRetryTask: Task<Void, Never>?
    private var agyInitRecoveryTask: Task<Void, Never>?
    /// `(sessionID|conversation)` keys observed in a clean boundary (Stop(fullyIdle: true) on that PID,
    /// transcript-verified SessionStart on that PID, or transcript-corroborated idle composer)
    /// AFTER this engine started; prevents auto-approving pre-startup dialogs opened while
    /// AutoApprove was closed or offline, without letting a sibling PID clear an older session.
    var agyObservedCleanSessions: Set<String> = []
    private var agyIdleCheckTasks: [String: (conversation: String, generation: String, screenHash: String, task: Task<Void, Never>)] = [:]
    private var agySessionStartCleanTasks: [String: (conversation: String, revision: UUID, task: Task<Void, Never>)] = [:]
    private var agyPendingReconcileConversations: Set<String> = []
    private let agyGlobalHold = AgyGlobalHold()
    private let agyActiveGuardedConversations = AgyConversationGuardSet()
    private let agyPersistenceWriteLock = NSLock()
    private let agyOwnerLock = AgyOwnerLock()
    private var agyPersistenceRunStop = AgyGlobalHold()
    package var agyPersistenceRetryDelay: TimeInterval = 1
    package var agyBeforeDetachedPersistenceWrite: (@Sendable () -> Void)?
    package var agyBeforeDetachedPersistenceSeal: (@Sendable () -> Void)?
    private var isAgyGloballyHeld: Bool { agyReceiptStoreCorrupted || agyPersistenceDirty || agyInitReadWasContended }
    private func syncAgyGlobalHold() { agyGlobalHold.set(isAgyGloballyHeld) }
    private func syncAgyGuardedConversations() {
        let active = Set(agyHookGuards.compactMap { key, value in value.isActive ? key.lowercased() : nil })
        agyActiveGuardedConversations.replace(with: active)
    }
    private static let agyOutdatedVSCodeDetail = "VS Code의 AutoApprove Bridge 확장을 최신 버전으로 업데이트하고 창을 새로고침해야 agy 자동 승인을 사용할 수 있습니다. 터미널에서 직접 확인해주세요."
    private static let agyPreStartupReviewDetail = "AutoApprove 시작 전에 진행된 agy 대화의 승인 요청은 안전을 위해 터미널에서 직접 확인해주세요. 현재 작업이 완료되면 다음 요청부터 자동 승인됩니다."
    private nonisolated static func agyHookGuardCleanSealURL(in directory: URL) -> URL {
        directory.appendingPathComponent("agy-hook-guard-clean")
    }
    /// Permanent failure marker (never unlinked by init-pending recovery cleanup).
    private nonisolated static func agyHookGuardFailureMarkerURL(in directory: URL) -> URL {
        directory.appendingPathComponent("agy-hook-guard-unsaved")
    }
    /// Per-run init-contention pending marker (separate filename from permanent failure marker).
    private nonisolated static func agyHookGuardInitPendingURL(in directory: URL) -> URL {
        directory.appendingPathComponent("agy-hook-guard-init-pending")
    }
    private nonisolated static func agyInitPendingSentinelPayload(token: String) -> String {
        "init_pending:\(token)\n"
    }
    private nonisolated static func openRegularFileNonBlocking(at path: String, flags: Int32, mode: mode_t = 0) -> (fd: Int32, err: Int32) {
        var preSt = stat()
        if lstat(path, &preSt) == 0 {
            guard (preSt.st_mode & S_IFMT) == S_IFREG else { return (-1, EFTYPE) }
        } else if errno != ENOENT {
            return (-1, errno)
        }
        let fd = open(path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
        guard fd >= 0 else { return (-1, errno) }
        var fdSt = stat()
        guard fstat(fd, &fdSt) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            return (-1, err)
        }
        guard (fdSt.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fd)
            return (-1, EFTYPE)
        }
        return (fd, 0)
    }
    private nonisolated static func writeExclusiveMarkerFile(at url: URL, payload: String) -> Bool {
        let opened = openRegularFileNonBlocking(at: url.path, flags: O_WRONLY | O_CREAT | O_EXCL, mode: 0o600)
        if opened.fd >= 0 {
            let fd = opened.fd
            defer { _ = Darwin.close(fd) }
            let bytes = Array(payload.utf8)
            var offset = 0
            let ok = bytes.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while offset < bytes.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                    if n <= 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += n
                }
                return true
            }
            return ok
        }
        return opened.err == EEXIST
    }
    private nonisolated static func ensureAgyInitPendingSentinel(in directory: URL, token: String) -> Bool {
        let url = agyHookGuardInitPendingURL(in: directory)
        let payload = agyInitPendingSentinelPayload(token: token)
        let opened = openRegularFileNonBlocking(at: url.path, flags: O_WRONLY | O_CREAT | O_EXCL, mode: 0o600)
        if opened.fd >= 0 {
            let fd = opened.fd
            defer { _ = Darwin.close(fd) }
            let bytes = Array(payload.utf8)
            var written = 0
            let ok = bytes.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while written < bytes.count {
                    let n = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                    if n <= 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    written += n
                }
                return true
            }
            return ok
        }
        if opened.err == EEXIST, let existing = try? readAgyCleanSeal(at: url), existing == payload {
            return true
        }
        return false
    }
    private enum AgyMarkerCheckResult: Equatable, Sendable {
        case clean
        case foreignOrDirty
        case ownerPathLost(String)
        case ioError(String)
    }
    /// Checks `.agy-owner.lock` state slot (`clean\n` or THIS run's `active:<runToken>\n`),
    /// permanent `agy-hook-guard-unsaved` absence (`ENOENT`), and `agy-hook-guard-init-pending`
    /// absence or exact match with THIS run's `allowedInitToken`. Distinguishes owner path loss/replacement
    /// (`.ownerPathLost`), transient I/O errors (`.ioError`), and foreign/dirty markers (`.foreignOrDirty`).
    private nonisolated static func checkAgyMarkers(
        in directory: URL,
        allowedInitToken: String?,
        allowedOwnerRunToken: String?,
        ownerLock: AgyOwnerLock? = nil
    ) -> AgyMarkerCheckResult {
        let slotState = ownerLock?.readSlotState(in: directory) ?? AgyOwnerLock.readSlotStateStateless(in: directory)
        switch slotState {
        case .clean:
            break
        case .active(let token):
            guard let allowedOwnerRunToken, token == allowedOwnerRunToken else {
                return .foreignOrDirty
            }
        case .dirtyOrForeign:
            return .foreignOrDirty
        case .pathLostOrReplaced:
            return .ownerPathLost("agy 소유자 잠금 파일 경로가 변경되거나 제거되었습니다.")
        case .ioError:
            return .ioError("agy 소유자 잠금 상태를 읽지 못했습니다.")
        }
        let failureURL = agyHookGuardFailureMarkerURL(in: directory)
        var st = stat()
        if lstat(failureURL.path, &st) == 0 {
            return .foreignOrDirty
        }
        if errno != ENOENT {
            return .ioError("agy 실패 표식 상태를 확인하지 못했습니다.")
        }
        let initPendingURL = agyHookGuardInitPendingURL(in: directory)
        if lstat(initPendingURL.path, &st) != 0 {
            if errno == ENOENT { return .clean }
            return .ioError("agy 초기화 보류 표식 상태를 확인하지 못했습니다.")
        }
        guard let token = allowedInitToken else {
            return .foreignOrDirty
        }
        let text: String
        do {
            text = try readAgyCleanSeal(at: initPendingURL)
        } catch {
            return .ioError("agy 초기화 보류 표식을 읽지 못했습니다.")
        }
        return text == agyInitPendingSentinelPayload(token: token) ? .clean : .foreignOrDirty
    }
    package nonisolated static func agyCleanSealDigest(
        storeID: String,
        writeNonce: String,
        completed: String,
        unconfirmed: String,
        guards: String
    ) -> String {
        PromptDetector.fingerprint([storeID, writeNonce, completed, unconfirmed, guards].joined(separator: "\n"))
    }
    private func recordAgyPendingInitGuardOp(_ op: AgyPendingInitGuardOp) {
        guard !agyReceiptStoreCorrupted else { return }
        // Order- and ownership-preserving compaction before enforcing hard memory/replay caps.
        switch op {
        case .clearOwnerIdle(let conv, let owner):
            agyPendingInitGuardOps.removeAll { existing in
                switch existing {
                case .addCall(let c, _, let o) where c == conv && o == owner: return true
                case .addUntilIdle(let c, let o) where c == conv && o == owner: return true
                case .clearOwnerIdle(let c, let o) where c == conv && o == owner: return true
                default: return false
                }
            }
        case .addUntilIdle(let conv, let owner):
            agyPendingInitGuardOps.removeAll { existing in
                if case .addUntilIdle(let c, let o) = existing, c == conv && o == owner { return true }
                return false
            }
        case .addCall(let conv, let callID, let owner):
            agyPendingInitGuardOps.removeAll { existing in
                if case .addCall(let c, let id, let o) = existing, c == conv && id == callID && o == owner { return true }
                return false
            }
        case .clearCall:
            break
        }
        let addedOwners: Int
        if case .clearCall(_, _, _, let snap) = op { addedOwners = snap.count } else { addedOwners = 0 }
        if agyPendingInitGuardOps.count >= Self.agyPendingInitGuardOpsLimit ||
            agyPendingInitGuardOpsOwnerCount + addedOwners > Self.agyPendingInitGuardOpsOwnerLimit {
            agyInitRecoveryTask?.cancel(); agyInitRecoveryTask = nil
            markAgyExternalConflict("초기화 잠금 경합이 장시간 지속되어 안전을 위해 agy 자동 승인을 수동 보류했습니다.")
            return
        }
        agyPendingInitGuardOps.append(op)
        agyPendingInitGuardOpsOwnerCount += addedOwners
    }
    /// Attempts to persist a restart-visible fail-closed invalidation without ever mutating SQLite
    /// or unlinking `agy-hook-guard-clean` outside `compareAndSetAgyValues`:
    ///   D) In-place `pwrite(ownerFD, "dirty\n", ...)` + `fsync` on THIS instance's already-held `.agy-owner.lock`
    ///      (confirmed ONLY if `lstat` verifies `ownerFD` still matches the live `.agy-owner.lock` path).
    ///   B) Exclusively create permanent `agy-hook-guard-unsaved` marker in `paths.directory`.
    @discardableResult
    private func attemptDurableAgyInvalidationNow(payload: String) -> Bool {
        let directory = paths.directory
        let markedOwnerSlotDirty = agyOwnerLock.markDirtyInPlace(in: directory)
        let markerPresent: Bool
        do {
            markerPresent = try agyOwnerLock.withOwnership(in: directory) {
                Self.writeExclusiveMarkerFile(at: Self.agyHookGuardFailureMarkerURL(in: directory), payload: payload)
            }
        } catch {
            markerPresent = false
        }
        let confirmed = markedOwnerSlotDirty || markerPresent
        if confirmed {
            agyDurableInvalidationConfirmed = true
        }
        return confirmed
    }
    private func scheduleAgyDurableInvalidationRetry() {
        let runStop = agyPersistenceRunStop
        guard agyPendingDurableInvalidation, !remoteInputStopped, !runStop.isHeld,
              agyDurableInvalidationTask == nil else { return }
        let initialDelay = max(0.01, agyPersistenceRetryDelay)
        agyDurableInvalidationTask = Task { [weak self] in
            var backoff: TimeInterval = initialDelay
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000)) } catch { return }
                guard !Task.isCancelled, let self, !self.remoteInputStopped, !runStop.isHeld,
                      self.agyPersistenceRunStop === runStop else { return }
                guard self.agyPendingDurableInvalidation else {
                    self.agyDurableInvalidationTask = nil
                    return
                }
                if self.attemptDurableAgyInvalidationNow(payload: self.agyPendingDurableInvalidationPayload) {
                    self.agyPendingDurableInvalidation = false
                    self.agyDurableInvalidationTask = nil
                    return
                }
                backoff = min(15, backoff * 2)
            }
        }
    }
    private func failClosedWithDurableAgyInvalidation(_ message: String, payload: String) {
        markAgyExternalConflict(message)
        agyInitRecoveryTask?.cancel(); agyInitRecoveryTask = nil
        if attemptDurableAgyInvalidationNow(payload: payload) {
            agyPendingDurableInvalidation = false
            agyDurableInvalidationTask?.cancel(); agyDurableInvalidationTask = nil
        } else {
            agyPendingDurableInvalidation = true
            agyPendingDurableInvalidationPayload = payload
            scheduleAgyDurableInvalidationRetry()
        }
    }
    private nonisolated static func tryWithAgyPersistenceFileLock<T>(in directory: URL, allowReadOnlySkip: Bool = false, _ body: () throws -> T) throws -> T {
        let lockURL = directory.appendingPathComponent(".agy-persistence.lock")
        let opened = openRegularFileNonBlocking(at: lockURL.path, flags: O_RDWR | O_CREAT, mode: 0o600)
        if opened.fd < 0 {
            if allowReadOnlySkip && (opened.err == EACCES || opened.err == EROFS || opened.err == EPERM) {
                return try body()
            }
            throw AppError.message("agy 영속성 잠금 파일을 열지 못했습니다.")
        }
        let fd = opened.fd
        defer { _ = Darwin.close(fd) }
        var rc: Int32
        repeat {
            rc = flock(fd, LOCK_EX | LOCK_NB)
        } while rc != 0 && errno == EINTR
        if rc != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw AgyFileLockError.busy }
            throw AppError.message("agy 영속성 잠금을 획득하지 못했습니다.")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
    private nonisolated static func readAgyCleanSeal(at url: URL) throws -> String {
        let opened = openRegularFileNonBlocking(at: url.path, flags: O_RDONLY)
        guard opened.fd >= 0 else { throw AppError.message("agy 무결성 봉인을 읽지 못했습니다.") }
        let handle = FileHandle(fileDescriptor: opened.fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let maxBytes = 256
        guard fstat(opened.fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= Int64(maxBytes),
              let data = try handle.read(upToCount: maxBytes + 1),
              data.count <= maxBytes,
              data.count == Int(info.st_size),
              let text = String(data: data, encoding: .utf8) else {
            throw AppError.message("agy 무결성 봉인 형식이 올바르지 않습니다.")
        }
        return text
    }
    private var agyHookGuardCleanSealURL: URL { Self.agyHookGuardCleanSealURL(in: paths.directory) }
    private var agyActiveLeases: [String: (conversation: String, generation: String, screenHash: String, cwd: String, requestIdentity: String, lease: AgyApprovalLease)] = [:]
    private var agyVSCodePermits: [String: (sessionID: String, conversation: String, lease: AgyApprovalLease, permit: TerminalApprovalPermit)] = [:]
    private var agyCorroborationTasks: [String: (token: UUID, conversation: String, generation: String, screenHash: String, cwd: String, task: Task<Void, Never>)] = [:]
    private var agyReceiptReconcileTask: Task<Void, Never>?
    var agyPendingApproval: @Sendable (String, AgyParsedDialog) -> AgyTranscript.PendingApproval? = { AgyTranscript.pendingApproval(conversation: $0, dialog: $1) }
    var agyCompletedStepBound: @Sendable (String) -> Int? = { AgyTranscript.completedStepBound(conversation: $0) }
    var agyConversationIsTurnIdle: @Sendable (String) -> Bool = { AgyTranscript.isTurnIdle(conversation: $0) }
    var agyConversationIsSessionStartClean: @Sendable (String) -> Bool = { AgyTranscript.isSessionStartClean(conversation: $0) }
    var agyConversationStaleInactive: @Sendable (String) -> Bool = { AgyTranscript.isConversationStaleInactive(conversation: $0) }
    var agyProcessConversation: @Sendable (Int32, String) -> String? = { ProcessOpenFiles.agyConversation(pid: $0, started: $1) }
    var agyProcessCWD: @Sendable (Int32) -> String? = { ProcessDiscovery.workingDirectories(pids: [$0])[$0] }

    private func agyScreenChannel(for session: AgentSession) -> ApprovalChannel {
        if session.channel == .vscodeScreen {
            return (session.bridgeID.flatMap { peers[$0] } != nil && session.terminalID != nil) ? .vscodeScreen : .none
        }
        if let host = ScreenHost(channel: session.channel) {
            return (screenConnections[host]?.enabled == true && screenConnections[host]?.permissionBlocked != true) ? host.channel : .none
        }
        if let host = ScreenHost(kind: session.terminal) {
            return (screenConnections[host]?.enabled == true && screenConnections[host]?.permissionBlocked != true) ? host.channel : .none
        }
        if let peerID = session.bridgeID, peers[peerID] != nil, session.terminalID != nil {
            return .vscodeScreen
        }
        return .none
    }

    private func agyVSCodeTerminalSupportsPermit(for session: AgentSession) -> Bool {
        guard let peerID = session.bridgeID, peers[peerID] != nil,
              let terminalID = session.terminalID,
              let registration = bridges[peerID]?.first(where: { $0["id"] as? String == terminalID }),
              let flag = registration["agyPermitApproval"] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }

    private func agyHostSupportsAtomicPermit(_ channel: ApprovalChannel, for session: AgentSession) -> Bool {
        guard channel.isScreen && channel != .orcaScreen && channel != .tmuxScreen else { return false }
        if channel == .vscodeScreen { return agyVSCodeTerminalSupportsPermit(for: session) }
        return true
    }

    private func loadAgyPersistentStateFromStore(allowContentionDeferral: Bool) {
        do {
            try agyOwnerLock.withOwnership(in: paths.directory, readOnly: true) {
                try Self.tryWithLock(agyPersistenceWriteLock) {
                    try Self.tryWithAgyPersistenceFileLock(in: paths.directory, allowReadOnlySkip: true) {
                        if Self.checkAgyMarkers(
                            in: paths.directory,
                            allowedInitToken: agyInitPendingSentinelToken,
                            allowedOwnerRunToken: agyOwnerRunToken,
                            ownerLock: agyOwnerLock
                        ) != .clean {
                            agyReceiptStoreCorrupted = true
                        }
                        let initializedVal = try store.strictValue("agyHookGuardsInitialized")
                        let savedStoreID = try store.strictValue("agyStoreID")
                        let savedWriteNonce = try store.strictValue("agyWriteNonce")
                        let cleanSealURL = Self.agyHookGuardCleanSealURL(in: paths.directory)
                        var statBuf = stat()
                        let cleanSealExists = lstat(cleanSealURL.path, &statBuf) == 0
                        if !cleanSealExists && errno != ENOENT {
                            throw AppError.message("agy 무결성 봉인 상태를 확인하지 못했습니다.")
                        }
                        let savedCompleted = try store.strictValue("agyApprovalReceipts")
                        let decodedCompleted = try savedCompleted.map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
                        let savedUnconfirmed = try store.strictValue("agyUnconfirmedReceipts")
                        let decodedUnconfirmed = try savedUnconfirmed.map { Set(try JSONDecoder().decode([String].self, from: Data($0.utf8))) }
                        let savedGuards = try store.strictValue("agyHookGuards")
                        let decodedGuards = try savedGuards.map { try JSONDecoder().decode([String: AgyHookGuardState].self, from: Data($0.utf8)) }
                        if initializedVal != nil || savedStoreID != nil || savedWriteNonce != nil ||
                            savedGuards != nil || savedCompleted != nil || savedUnconfirmed != nil || cleanSealExists {
                            guard initializedVal == "true",
                                  let savedStoreID, !savedStoreID.isEmpty,
                                  let savedWriteNonce, !savedWriteNonce.isEmpty,
                                  let savedCompleted, let decodedCompleted,
                                  let savedUnconfirmed, let decodedUnconfirmed,
                                  let savedGuards, let decodedGuards,
                                  cleanSealExists else {
                                throw AppError.message("agy 영속 상태가 불완전합니다.")
                            }
                            let seal = try Self.readAgyCleanSeal(at: cleanSealURL)
                            let expected = Self.agyCleanSealDigest(
                                storeID: savedStoreID,
                                writeNonce: savedWriteNonce,
                                completed: savedCompleted,
                                unconfirmed: savedUnconfirmed,
                                guards: savedGuards
                            )
                            guard seal == expected else {
                                throw AppError.message("agy 무결성 봉인이 일치하지 않습니다.")
                            }
                            guard try store.verifyOnDiskAgyMatches(
                                expectedStoreID: savedStoreID,
                                expectedNonce: savedWriteNonce,
                                expectedDigest: expected,
                                digestBuilder: { Self.agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) }
                            ) == .matched else {
                                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
                            }
                            guard let fileID = AuditStore.agyTargetIdentity(at: paths.database) else {
                                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
                            }
                            agyApprovalReceipts = decodedCompleted
                            agyUnconfirmedReceipts = decodedUnconfirmed
                            agyHookGuards = decodedGuards
                            agyRestoredGuardSnapshots = decodedGuards
                            agyLastKnownCleanSeal = AgyPersistedTag(storeID: savedStoreID, writeNonce: savedWriteNonce, digest: seal, fileDev: fileID.dev, fileIno: fileID.ino)
                            agyUnsealedStateBox.set(nil)
                            agyHookGuardsInitialized = true
                        } else {
                            guard agyLastKnownCleanSeal == nil else {
                                throw AppError.message("agy 영속 상태가 사라졌습니다.")
                            }
                            guard try store.verifyOnDiskAgyBaselineIsEmpty() == .matched else {
                                throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
                            }
                            agyApprovalReceipts = []
                            agyUnconfirmedReceipts = []
                            agyHookGuards = [:]
                            agyRestoredGuardSnapshots = [:]
                            agyLastKnownCleanSeal = nil
                            agyUnsealedStateBox.set(nil)
                            agyHookGuardsInitialized = false
                        }
                    }
                }
            }
        } catch AgyOwnerLockError.busy where allowContentionDeferral {
            agyInitReadWasContended = true
        } catch AgyFileLockError.busy where allowContentionDeferral {
            agyInitReadWasContended = true
        } catch AuditStore.StrictReadError.busy where allowContentionDeferral {
            agyInitReadWasContended = true
        } catch {
            agyReceiptStoreCorrupted = true
        }
    }

    private func finalizeAgyInitRecovery() {
        guard !agyReceiptStoreCorrupted, !agyInitReadWasContended else {
            syncAgyGlobalHold()
            return
        }
        let ops = agyPendingInitGuardOps
        agyPendingInitGuardOps.removeAll()
        agyPendingInitGuardOpsOwnerCount = 0
        var mergedAny = false
        for op in ops {
            switch op {
            case .addCall(let conv, let callID, let owner):
                var state = agyHookGuards[conv] ?? AgyHookGuardState()
                let before = state
                state.addCallGuard(callID, owner: owner)
                if state != before {
                    agyHookGuards[conv] = state
                    mergedAny = true
                }
                agyRestoredGuardSnapshots.removeValue(forKey: conv)
            case .addUntilIdle(let conv, let owner):
                var state = agyHookGuards[conv] ?? AgyHookGuardState()
                let before = state
                state.addUntilIdleGuard(owner: owner)
                if state != before {
                    agyHookGuards[conv] = state
                    mergedAny = true
                }
                agyRestoredGuardSnapshots.removeValue(forKey: conv)
            case .clearCall(let conv, let callID, let owner, let endedOwnersSnapshot):
                if var state = agyHookGuards[conv] {
                    let before = state
                    // Replay using the exact `endedOwnersSnapshot` captured when this PostToolUse arrived,
                    // never widening clear scope to siblings that exited after the hook was received.
                    state.clearCallGuard(callID, owner: owner, endedOwners: endedOwnersSnapshot)
                    if state != before {
                        if state.isActive {
                            agyHookGuards[conv] = state
                        } else {
                            agyHookGuards.removeValue(forKey: conv)
                            agyRestoredGuardSnapshots.removeValue(forKey: conv)
                        }
                        mergedAny = true
                    }
                }
            case .clearOwnerIdle(let conv, let owner):
                if var state = agyHookGuards[conv] {
                    let before = state
                    state.clearGuardsOwned(by: owner)
                    if state != before {
                        if state.isActive {
                            agyHookGuards[conv] = state
                        } else {
                            agyHookGuards.removeValue(forKey: conv)
                            agyRestoredGuardSnapshots.removeValue(forKey: conv)
                        }
                        mergedAny = true
                    }
                }
            }
        }
        for conv in agyOnlineRiskyConversations {
            agyRestoredGuardSnapshots.removeValue(forKey: conv)
            agyGuardRevisions[conv, default: 0] &+= 1
        }
        if mergedAny {
            // Persist replayed online guard operations BEFORE lifting global hold; on success,
            // `saveAgyPersistentState()` atomically clears our own init-pending sentinel.
            _ = saveAgyPersistentState()
            return
        }
        if let token = agyInitPendingSentinelToken {
            let initPendingURL = Self.agyHookGuardInitPendingURL(in: paths.directory)
            do {
                try agyOwnerLock.withOwnership(in: paths.directory) {
                    try Self.tryWithLock(agyPersistenceWriteLock) {
                        try Self.tryWithAgyPersistenceFileLock(in: paths.directory) {
                            switch Self.checkAgyMarkers(
                                in: paths.directory,
                                allowedInitToken: token,
                                allowedOwnerRunToken: agyOwnerRunToken,
                                ownerLock: agyOwnerLock
                            ) {
                            case .clean:
                                break
                            case .foreignOrDirty:
                                throw AgyPersistenceConflictError.externalUpdate
                            case .ownerPathLost(let msg):
                                throw AgySealReadError.ownerPathLost(msg)
                            case .ioError(let msg):
                                throw AgySealReadError.unreadable(msg)
                            }
                            if unlink(initPendingURL.path) != 0 && errno != ENOENT {
                                throw AppError.message("agy 초기화 보류 표식을 정리하지 못했습니다.")
                            }
                        }
                    }
                }
                agyInitPendingSentinelToken = nil
            } catch {
                if let sealErr = error as? AgySealReadError {
                    if case .ownerPathLost = sealErr {
                        agyOwnerRunToken = nil
                        agyLastOwnActiveToken = nil
                    }
                    failClosedWithDurableAgyInvalidation(
                        sealErr.localizedDescription,
                        payload: "init_marker_io\n"
                    )
                } else if error is AgyPersistenceConflictError || error is AgyOwnerLockError {
                    markAgyExternalConflict(error.localizedDescription)
                } else {
                    markAgyPersistenceFailed(error.localizedDescription)
                }
                return
            }
        }
        pruneAgyConversationMetadata()
        syncAgyGlobalHold()
    }

    private func recoverOrRefreshAgyStateOnStart() {
        if agyPersistenceDirty && !agyReceiptStoreCorrupted {
            if verifyNoExternalAgyUpdateBeforeRetry() {
                scheduleAgyPersistenceRetry()
            } else {
                markAgyExternalConflict("다른 인스턴스가 agy 영속 상태를 갱신했습니다.")
            }
            return
        }
        guard !agyReceiptStoreCorrupted else {
            syncAgyGlobalHold()
            return
        }
        agyInitReadWasContended = false
        loadAgyPersistentStateFromStore(allowContentionDeferral: true)
        if !agyReceiptStoreCorrupted && !agyInitReadWasContended && !agyHookGuardsInitialized {
            if !initializeAgyBaselineIfNeeded(preserveInitSentinel: !agyPendingInitGuardOps.isEmpty) && !agyInitReadWasContended && !agyPersistenceDirty {
                failClosedWithDurableAgyInvalidation(
                    snapshot.health.agyHoldReason ?? "agy 초기 영속 상태를 생성하지 못했습니다.",
                    payload: "start_init_failed\n"
                )
            }
        }
        finalizeAgyInitRecovery()
        if agyInitReadWasContended && !agyReceiptStoreCorrupted {
            scheduleAgyInitRecoveryRetry()
        }
    }

    /// Explicitly clears a prior `agy` persistence/crash hold after the user confirms recovery in Settings.
    /// Re-verifies exclusive ownership of `.agy-owner.lock`, preserves readable approval receipts so previously
    /// approved dialogs cannot replay, clears `agyObservedCleanSessions` so currently open `agy` sessions must
    /// still reach a fresh idle boundary before any 4-choice dialog can auto-approve, writes a fresh verified
    /// baseline seal + DB row, and re-arms the owner run token when running.
    public func resetAgyApprovalHold() throws {
        agyPersistenceRunStop.set(true)
        agyPersistenceRetryTask?.cancel(); agyPersistenceRetryTask = nil
        agyInitRecoveryTask?.cancel(); agyInitRecoveryTask = nil
        agyDurableInvalidationTask?.cancel(); agyDurableInvalidationTask = nil
        agyPersistenceWriteLock.withLock {}
        let wasRunning = server != nil
        if wasRunning {
            agyPersistenceRunStop = AgyGlobalHold()
            if !agyOwnerLock.isHeldAtLivePath(in: paths.directory) {
                agyOwnerLock.release()
                switch agyOwnerLock.acquire(in: paths.directory) {
                case .acquired: break
                case .alreadyOwned:
                    throw AppError.message("다른 AutoApprove 인스턴스가 실행 중이라 agy 보류를 해제할 수 없습니다.")
                case .ioError:
                    throw AppError.message("agy 소유자 잠금 파일에 접근할 수 없어 보류를 해제하지 못했습니다.")
                }
            }
        }
        var committedTag: AgyPersistedTag?
        var newRunToken: String?
        try agyOwnerLock.withOwnership(in: paths.directory) {
            try Self.tryWithLock(agyPersistenceWriteLock) {
                try Self.tryWithAgyPersistenceFileLock(in: paths.directory) {
                    guard let fileID = AuditStore.agyTargetIdentity(at: store.databasePath),
                          store.engineOpenedFileIdentity == nil ||
                            (store.engineOpenedFileIdentity?.dev == fileID.dev && store.engineOpenedFileIdentity?.ino == fileID.ino) else {
                        throw AppError.message("승인 기록 데이터베이스 파일이 변경되어 agy 보류를 해제할 수 없습니다.")
                    }
                    // Preserve any readable existing receipts so previously approved commands cannot replay.
                    if let savedCompleted = try? store.strictValue("agyApprovalReceipts"),
                       let list = try? JSONDecoder().decode([String].self, from: Data(savedCompleted.utf8)) {
                        var seen = Set(agyApprovalReceipts)
                        for item in list where seen.insert(item).inserted { agyApprovalReceipts.append(item) }
                        if agyApprovalReceipts.count > 500 {
                            agyApprovalReceipts.removeFirst(agyApprovalReceipts.count - 500)
                        }
                    }
                    if let savedUnconfirmed = try? store.strictValue("agyUnconfirmedReceipts"),
                       let list = try? JSONDecoder().decode([String].self, from: Data(savedUnconfirmed.utf8)) {
                        for item in list { agyUnconfirmedReceipts.insert(item) }
                    }
                    agyHookGuards.removeAll()
                    agyRestoredGuardSnapshots.removeAll()
                    agyOnlineRiskyConversations.removeAll()
                    agyGuardRevisions.removeAll()
                    agyPendingInitGuardOps.removeAll()
                    agyPendingInitGuardOpsOwnerCount = 0
                    agyObservedCleanSessions.removeAll()
                    revokeAllAgyLeases()
                    pruneOrphanedEndedAgySessionKeys()
                    let encoded = try encodeAgyPersistentSnapshot()
                    let newStoreID = UUID().uuidString
                    let newNonce = UUID().uuidString
                    let newDigest = Self.agyCleanSealDigest(
                        storeID: newStoreID,
                        writeNonce: newNonce,
                        completed: encoded.completed,
                        unconfirmed: encoded.unconfirmed,
                        guards: encoded.guards
                    )
                    try store.setValues([
                        "agyStoreID": newStoreID,
                        "agyWriteNonce": newNonce,
                        "agyApprovalReceipts": encoded.completed,
                        "agyUnconfirmedReceipts": encoded.unconfirmed,
                        "agyHookGuards": encoded.guards,
                        "agyHookGuardsInitialized": "true"
                    ])
                    let sealURL = Self.agyHookGuardCleanSealURL(in: paths.directory)
                    let failURL = Self.agyHookGuardFailureMarkerURL(in: paths.directory)
                    let initURL = Self.agyHookGuardInitPendingURL(in: paths.directory)
                    _ = unlink(failURL.path)
                    _ = unlink(initURL.path)
                    _ = unlink(sealURL.path)
                    _ = try Self.writeAgyCleanSeal(directory: paths.directory, digest: newDigest)
                    guard let postID = AuditStore.agyTargetIdentity(at: store.databasePath),
                          postID.dev == fileID.dev, postID.ino == fileID.ino else {
                        throw AppError.message("승인 기록 데이터베이스 파일이 변경되었습니다.")
                    }
                    if wasRunning {
                        let token = UUID().uuidString
                        guard agyOwnerLock.markActive(token: token) else {
                            throw AppError.message("agy 실행 상태 표식을 기록하지 못해 보류를 해제하지 못했습니다.")
                        }
                        newRunToken = token
                    }
                    committedTag = AgyPersistedTag(
                        storeID: newStoreID,
                        writeNonce: newNonce,
                        digest: newDigest,
                        fileDev: postID.dev,
                        fileIno: postID.ino
                    )
                }
            }
        }
        agyOwnerRunToken = newRunToken
        agyLastOwnActiveToken = newRunToken
        agyOwnerLockBroken = false
        agyReceiptStoreCorrupted = false
        agyInitReadWasContended = false
        agyPersistenceDirty = false
        agyPendingDurableInvalidation = false
        agyDurableInvalidationConfirmed = false
        agyInitPendingSentinelToken = nil
        agyUnsealedStateBox.set(nil)
        agyLastKnownCleanSeal = committedTag
        agyHookGuardsInitialized = true
        snapshot.health.agyHoldReason = nil
        syncAgyGlobalHold()
        if wasRunning {
            let pendingConvs = allUnconfirmedAgyConversations()
            if !pendingConvs.isEmpty { scheduleAgyReceiptReconciliation(conversations: pendingConvs) }
        }
        publish()
    }

    private func scheduleAgyInitRecoveryRetry() {
        let runStop = agyPersistenceRunStop
        guard agyInitReadWasContended, !agyReceiptStoreCorrupted, !remoteInputStopped,
              !runStop.isHeld, agyInitRecoveryTask == nil else { return }
        let initialDelay = max(0.01, agyPersistenceRetryDelay)
        agyInitRecoveryTask = Task { [weak self] in
            var backoff: TimeInterval = initialDelay
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000)) } catch { return }
                guard !Task.isCancelled, let self, !self.remoteInputStopped, !runStop.isHeld,
                      self.agyPersistenceRunStop === runStop else { return }
                guard self.agyInitReadWasContended, !self.agyReceiptStoreCorrupted else {
                    self.agyInitRecoveryTask = nil
                    return
                }
                self.agyInitReadWasContended = false
                self.loadAgyPersistentStateFromStore(allowContentionDeferral: true)
                if !self.agyReceiptStoreCorrupted && !self.agyInitReadWasContended && !self.agyHookGuardsInitialized {
                    if !self.initializeAgyBaselineIfNeeded(preserveInitSentinel: !self.agyPendingInitGuardOps.isEmpty) && !self.agyInitReadWasContended && !self.agyPersistenceDirty {
                        self.failClosedWithDurableAgyInvalidation(
                            self.snapshot.health.agyHoldReason ?? "agy 초기 영속 상태를 생성하지 못했습니다.",
                            payload: "retry_init_failed\n"
                        )
                    }
                }
                self.finalizeAgyInitRecovery()
                if !self.agyInitReadWasContended || self.agyReceiptStoreCorrupted {
                    self.agyInitRecoveryTask = nil
                    if !self.isAgyGloballyHeld {
                        let pendingConvs = self.allUnconfirmedAgyConversations()
                        if !pendingConvs.isEmpty { self.scheduleAgyReceiptReconciliation(conversations: pendingConvs) }
                    }
                    return
                }
                backoff = min(15, backoff * 2)
            }
        }
    }

    private nonisolated static func readAgyDatabaseTag(store: AuditStore) throws -> AgyPersistedTag? {
        guard let fileID = AuditStore.agyTargetIdentity(at: store.databasePath),
              try store.strictValue("agyHookGuardsInitialized") == "true",
              let storeID = try store.strictValue("agyStoreID"), !storeID.isEmpty,
              let writeNonce = try store.strictValue("agyWriteNonce"), !writeNonce.isEmpty,
              let savedCompleted = try store.strictValue("agyApprovalReceipts"),
              let savedUnconfirmed = try store.strictValue("agyUnconfirmedReceipts"),
              let savedGuards = try store.strictValue("agyHookGuards") else {
            return nil
        }
        let digest = agyCleanSealDigest(
            storeID: storeID,
            writeNonce: writeNonce,
            completed: savedCompleted,
            unconfirmed: savedUnconfirmed,
            guards: savedGuards
        )
        return AgyPersistedTag(storeID: storeID, writeNonce: writeNonce, digest: digest, fileDev: fileID.dev, fileIno: fileID.ino)
    }

    private func verifyNoExternalAgyUpdateBeforeRetry() -> Bool {
        do {
            return try Self.tryWithLock(agyPersistenceWriteLock) {
                try Self.tryWithAgyPersistenceFileLock(in: paths.directory, allowReadOnlySkip: true) {
                    guard Self.checkAgyMarkers(
                        in: paths.directory,
                        allowedInitToken: agyInitPendingSentinelToken,
                        allowedOwnerRunToken: agyOwnerRunToken ?? agyLastOwnActiveToken,
                        ownerLock: agyOwnerLock
                    ) == .clean else {
                        return false
                    }
                    let cleanSealURL = Self.agyHookGuardCleanSealURL(in: paths.directory)
                    var statBuf = stat()
                    if lstat(cleanSealURL.path, &statBuf) == 0 {
                        let currentSeal = try Self.readAgyCleanSeal(at: cleanSealURL)
                        guard let expected = agyLastKnownCleanSeal, currentSeal == expected.digest else {
                            return false
                        }
                        guard let diskTag = try Self.readAgyDatabaseTag(store: store), diskTag == expected else {
                            return false
                        }
                        return try store.verifyOnDiskAgyMatches(
                            expectedStoreID: expected.storeID,
                            expectedNonce: expected.writeNonce,
                            expectedDigest: expected.digest,
                            digestBuilder: { Self.agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) }
                        ) == .matched
                    } else if errno == ENOENT {
                        guard let expectedUnsealed = agyUnsealedStateBox.get(),
                              let diskTag = try Self.readAgyDatabaseTag(store: store),
                              diskTag == expectedUnsealed else {
                            return false
                        }
                        return try store.verifyOnDiskAgyMatches(
                            expectedStoreID: expectedUnsealed.storeID,
                            expectedNonce: expectedUnsealed.writeNonce,
                            expectedDigest: expectedUnsealed.digest,
                            digestBuilder: { Self.agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) }
                        ) == .matched
                    } else {
                        return false
                    }
                }
            }
        } catch AgyFileLockError.busy {
            return true
        } catch AuditStore.StrictReadError.busy {
            return true
        } catch {
            return false
        }
    }

    private func initializeAgyBaselineIfNeeded(preserveInitSentinel: Bool = false, allowRetryTask: Bool = true) -> Bool {
        do {
            var alreadyPopulated = false
            var createdTag: AgyPersistedTag?
            try agyOwnerLock.withOwnership(in: paths.directory) {
                try Self.tryWithLock(agyPersistenceWriteLock) {
                    try Self.tryWithAgyPersistenceFileLock(in: paths.directory) {
                        let existingInit = try store.strictValue("agyHookGuardsInitialized")
                        let existingStoreID = try store.strictValue("agyStoreID")
                        let existingNonce = try store.strictValue("agyWriteNonce")
                        let existingGuards = try store.strictValue("agyHookGuards")
                        let existingCompleted = try store.strictValue("agyApprovalReceipts")
                        let existingUnconfirmed = try store.strictValue("agyUnconfirmedReceipts")
                        var statBuf = stat()
                        let sealExists = lstat(Self.agyHookGuardCleanSealURL(in: paths.directory).path, &statBuf) == 0
                        if !sealExists && errno != ENOENT {
                            throw AgySealReadError.unreadable("agy 무결성 봉인 상태를 확인하지 못했습니다.")
                        }
                        if existingInit != nil || existingStoreID != nil || existingNonce != nil ||
                            existingGuards != nil || existingCompleted != nil || existingUnconfirmed != nil || sealExists {
                            alreadyPopulated = true
                            return
                        }
                        let encoded = try encodeAgyPersistentSnapshot()
                        let outcome = Self.writeAgyDatabaseUnsealed(
                            store: store,
                            directory: paths.directory,
                            completed: encoded.completed,
                            unconfirmed: encoded.unconfirmed,
                            guards: encoded.guards,
                            expectedPreviousSeal: nil,
                            expectedUnsealed: nil,
                            requireExistingBaseline: false,
                            allowedInitSentinelToken: agyInitPendingSentinelToken,
                            allowedOwnerRunToken: agyOwnerRunToken,
                            ownerLock: agyOwnerLock
                        )
                        switch outcome {
                        case .written(let tag):
                            agyUnsealedStateBox.set(tag)
                            agyHookGuardsInitialized = true
                            try Self.publishVerifiedAgyCleanSeal(
                                store: store,
                                directory: paths.directory,
                                tag: tag,
                                allowedInitSentinelToken: agyInitPendingSentinelToken,
                                removeInitSentinel: !preserveInitSentinel,
                                allowedOwnerRunToken: agyOwnerRunToken,
                                ownerLock: agyOwnerLock
                            )
                            agyUnsealedStateBox.set(nil)
                            createdTag = tag
                        case .failedAfterUnseal(let diskTag, let error):
                            agyUnsealedStateBox.set(diskTag)
                            if diskTag != nil, !agyHookGuardsInitialized {
                                agyHookGuardsInitialized = true
                            }
                            throw error
                        case .failedBeforeUnseal(let error):
                            throw error
                        }
                    }
                }
            }
            if alreadyPopulated {
                loadAgyPersistentStateFromStore(allowContentionDeferral: true)
                syncAgyGlobalHold()
                return !agyReceiptStoreCorrupted && !agyInitReadWasContended
            }
            if !preserveInitSentinel {
                agyInitPendingSentinelToken = nil
            }
            agyLastKnownCleanSeal = createdTag
            agyUnsealedStateBox.set(nil)
            agyHookGuardsInitialized = true
            agyPersistenceDirty = false
            snapshot.health.agyHoldReason = nil
            syncAgyGlobalHold()
            return true
        } catch AgyOwnerLockError.busy {
            agyInitReadWasContended = true
            return false
        } catch AgyFileLockError.busy {
            if agyHookGuardsInitialized {
                if allowRetryTask {
                    markAgyPersistenceFailed("agy 영속성 잠금이 사용 중입니다.")
                } else {
                    agyPersistenceDirty = true
                    snapshot.health.agyHoldReason = "agy 영속성 잠금이 사용 중입니다."
                    syncAgyGlobalHold()
                }
            } else {
                agyInitReadWasContended = true
            }
            return false
        } catch AuditStore.StrictReadError.busy {
            if agyHookGuardsInitialized {
                if allowRetryTask {
                    markAgyPersistenceFailed("승인 기록 데이터베이스가 사용 중입니다.")
                } else {
                    agyPersistenceDirty = true
                    snapshot.health.agyHoldReason = "승인 기록 데이터베이스가 사용 중입니다."
                    syncAgyGlobalHold()
                }
            } else {
                agyInitReadWasContended = true
            }
            return false
        } catch {
            snapshot.health.agyHoldReason = error.localizedDescription
            return false
        }
    }

    private func hasActiveAgyHookGuard(conversation: String) -> Bool {
        agyHookGuards[conversation.lowercased()]?.isActive == true
    }

    private func agyKnownConversation(for sessionID: String) -> String? {
        if let id = agyEvents[sessionID]?.conversationId, !id.isEmpty { return id.lowercased() }
        if let session = sessions[sessionID], session.phase != .ended,
           let id = session.providerID, !id.isEmpty {
            return id.lowercased()
        }
        if let id = agyDiscoveredConversations[sessionID], !id.isEmpty { return id.lowercased() }
        return nil
    }

    private var liveAgyProcessKeys: Set<String> {
        var keys = Set<String>()
        for (id, s) in sessions where s.agent == .agy && s.phase != .ended { keys.insert(id) }
        for key in agyKnownProcessRecords.keys where !endedAgySessionKeys.contains(key) { keys.insert(key) }
        for key in agyEvents.keys where !endedAgySessionKeys.contains(key) { keys.insert(key) }
        return keys
    }

    private func isAgyOwnerReferencedInActiveGuards(_ owner: String) -> Bool {
        for state in agyHookGuards.values {
            if state.guardedUntilIdleOwners.contains(owner) { return true }
            if state.guardedCalls.values.contains(where: { $0.contains(owner) }) { return true }
        }
        return false
    }

    private func pruneEndedAgySessions(now: TimeInterval) {
        var pruneBefore = now - Self.endedAgySessionRetentionSeconds
        if let earliestActive = activeDiscoverySnapshotUptimes.values.min() {
            pruneBefore = min(pruneBefore, earliestActive)
        }
        var maxEvicted: TimeInterval = 0
        if !endedAgySessionUptimes.isEmpty {
            let expired = endedAgySessionUptimes.compactMap { key, endedAt in
                endedAt < pruneBefore ? (key, endedAt) : nil
            }
            for (key, endedAt) in expired {
                maxEvicted = max(maxEvicted, endedAt)
                endedAgySessionUptimes.removeValue(forKey: key)
                if !isAgyOwnerReferencedInActiveGuards(key) {
                    endedAgySessionKeys.remove(key)
                }
            }
        }
        if endedAgySessionUptimes.count > Self.endedAgySessionUptimesLimit {
            let overflow = endedAgySessionUptimes.count - Self.endedAgySessionUptimesLimit
            let oldestEntries = endedAgySessionUptimes
                .sorted { $0.value < $1.value }
                .prefix(overflow)
            for (key, endedAt) in oldestEntries {
                maxEvicted = max(maxEvicted, endedAt)
                endedAgySessionUptimes.removeValue(forKey: key)
                if !isAgyOwnerReferencedInActiveGuards(key) {
                    endedAgySessionKeys.remove(key)
                }
            }
        }
        if maxEvicted > endedAgyEvictionWatermark {
            endedAgyEvictionWatermark = maxEvicted
        }
        pruneOrphanedEndedAgySessionKeys()
    }

    private func pruneOrphanedEndedAgySessionKeys() {
        guard !endedAgySessionKeys.isEmpty else { return }
        endedAgySessionKeys = endedAgySessionKeys.filter { key in
            endedAgySessionUptimes[key] != nil || isAgyOwnerReferencedInActiveGuards(key)
        }
    }

    private func pruneAgyCleanSessions(forSessionID sessionID: String, preservingConversationID preserving: String? = nil) {
        let prefix = sessionID + "|"
        let keepKey = preserving.flatMap { $0.isEmpty ? nil : Self.agyCleanSessionKey(sessionID, conversation: $0) }
        agyObservedCleanSessions = agyObservedCleanSessions.filter { entry in
            guard entry.hasPrefix(prefix) else { return true }
            return keepKey != nil && entry == keepKey
        }
    }

    private func pruneAgyConversationMetadata(for conversation: String? = nil) {
        guard !agyInitReadWasContended else { return }
        defer { pruneOrphanedEndedAgySessionKeys() }
        if let conversation {
            let conv = conversation.lowercased()
            guard agyHookGuards[conv] == nil, agyRestoredGuardSnapshots[conv] == nil else { return }
            agyOnlineRiskyConversations.remove(conv)
            if !agyIdleCheckTasks.values.contains(where: { $0.conversation == conv }) {
                agyGuardRevisions.removeValue(forKey: conv)
            }
            return
        }
        let activeIdleConvs = Set(agyIdleCheckTasks.values.map(\.conversation))
        agyOnlineRiskyConversations = agyOnlineRiskyConversations.filter {
            agyHookGuards[$0] != nil || agyRestoredGuardSnapshots[$0] != nil
        }
        agyGuardRevisions = agyGuardRevisions.filter {
            agyHookGuards[$0.key] != nil || agyRestoredGuardSnapshots[$0.key] != nil || activeIdleConvs.contains($0.key)
        }
    }

    private func hasOtherActiveAgySession(conversation: String, excluding sessionID: String) -> Bool {
        let conv = conversation.lowercased()
        for key in liveAgyProcessKeys where key != sessionID {
            guard let known = agyKnownConversation(for: key) else {
                // Another live agy process (managed or nested) whose conversation ID is still unknown
                // may belong to `conversation`; treat as a potential sibling until identified or exited.
                return true
            }
            if known == conv { return true }
        }
        return false
    }

    private func isAgyConversationReferencedByActiveSession(_ conversation: String) -> Bool {
        let conv = conversation.lowercased()
        return liveAgyProcessKeys.contains { agyKnownConversation(for: $0) == conv }
    }

    private func isAgyGuardRecoverableViaTranscriptIdle(conversation: String, for sessionID: String) -> Bool {
        let conv = conversation.lowercased()
        guard let activeGuard = agyHookGuards[conv], activeGuard.isActive else { return false }
        guard agyRestoredGuardSnapshots[conv] == activeGuard else { return false }
        return !hasOtherActiveAgySession(conversation: conv, excluding: sessionID)
    }

    package static func agyCleanSessionKey(_ sessionID: String, conversation: String) -> String {
        sessionID + "|" + conversation.lowercased()
    }

    private func isAgySessionClean(_ sessionID: String, conversation: String) -> Bool {
        agyObservedCleanSessions.contains(Self.agyCleanSessionKey(sessionID, conversation: conversation))
    }

    private func cancelAgyIdleChecks(forConversation conversation: String) {
        let conv = conversation.lowercased()
        for (sid, entry) in agyIdleCheckTasks where entry.conversation == conv {
            agyIdleCheckTasks.removeValue(forKey: sid)?.task.cancel()
        }
        for (sid, entry) in agySessionStartCleanTasks where entry.conversation == conv {
            agySessionStartCleanTasks.removeValue(forKey: sid)?.task.cancel()
        }
    }

    private func scheduleAgySessionStartCleanCheck(sessionID: String, conversation: String, pid: Int32, started: String, expectedRevision: UUID) {
        let conv = conversation.lowercased()
        guard !isAgySessionClean(sessionID, conversation: conv),
              !hasActiveAgyHookGuard(conversation: conv),
              screens[sessionID]?.isCurrent != true,
              agyCorroborationTasks[sessionID] == nil,
              remoteObservedScreens[sessionID].map({ AgyCommandDialog.parse($0.raw) == nil }) ?? true else { return }
        agySessionStartCleanTasks.removeValue(forKey: sessionID)?.task.cancel()
        let checkClean = agyConversationIsSessionStartClean
        let task = Task { [weak self] in
            let provenClean: Bool = await Task.detached(priority: .utility) {
                checkClean(conv)
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.agySessionStartCleanTasks[sessionID]?.revision == expectedRevision else { return }
            self.agySessionStartCleanTasks.removeValue(forKey: sessionID)
            guard provenClean,
                  self.agyEvents[sessionID]?.revision == expectedRevision,
                  !self.hasActiveAgyHookGuard(conversation: conv),
                  self.screens[sessionID]?.isCurrent != true,
                  self.agyCorroborationTasks[sessionID] == nil,
                  self.remoteObservedScreens[sessionID].map({ AgyCommandDialog.parse($0.raw) == nil }) ?? true else { return }
            if let currentSession = self.sessions[sessionID] {
                guard currentSession.phase != .ended, currentSession.pid == pid, currentSession.started == started else { return }
            }
            self.agyObservedCleanSessions.insert(Self.agyCleanSessionKey(sessionID, conversation: conv))
        }
        agySessionStartCleanTasks[sessionID] = (conv, expectedRevision, task)
    }

    private func scheduleAgyIdleBoundaryCheck(sessionID: String, conversation: String, generation: String, raw: String) {
        let conv = conversation.lowercased()
        let expectedRecoverableGuard: AgyHookGuardState?
        if hasActiveAgyHookGuard(conversation: conv) {
            guard isAgyGuardRecoverableViaTranscriptIdle(conversation: conv, for: sessionID) else { return }
            expectedRecoverableGuard = agyHookGuards[conv]
        } else {
            guard !isAgySessionClean(sessionID, conversation: conv) else { return }
            expectedRecoverableGuard = nil
        }
        guard let session = sessions[sessionID], session.phase != .ended else { return }
        let screenHash = PromptDetector.fingerprint(raw)
        if let existing = agyIdleCheckTasks[sessionID],
           existing.conversation == conv,
           existing.generation == generation,
           existing.screenHash == screenHash {
            return
        }
        agyIdleCheckTasks.removeValue(forKey: sessionID)?.task.cancel()
        let pid = session.pid, started = session.started
        let expectedGuardRevision = agyGuardRevisions[conv] ?? 0
        let locate = agyProcessConversation, checkIdle = agyConversationIsTurnIdle
        let task = Task { [weak self] in
            let provenIdle: Bool = await Task.detached(priority: .utility) {
                guard locate(pid, started) == conv else { return false }
                return checkIdle(conv)
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.agyIdleCheckTasks[sessionID]?.screenHash == screenHash else { return }
            self.agyIdleCheckTasks.removeValue(forKey: sessionID)
            guard provenIdle,
                  let currentSession = self.sessions[sessionID],
                  currentSession.phase != .ended,
                  currentSession.pid == pid, currentSession.started == started,
                  (currentSession.providerID ?? self.agyEvents[sessionID]?.conversationId)?.lowercased() == conv,
                  let observed = self.remoteObservedScreens[sessionID],
                  observed.generation == generation,
                  ScreenTextEquality.identical(observed.raw, raw),
                  AgyComposerReadiness.isEmpty(observed.raw) else { return }
            if let expectedGuard = expectedRecoverableGuard {
                guard (self.agyGuardRevisions[conv] ?? 0) == expectedGuardRevision,
                      self.agyHookGuards[conv] == expectedGuard,
                      self.agyRestoredGuardSnapshots[conv] == expectedGuard,
                      !self.hasOtherActiveAgySession(conversation: conv, excluding: sessionID) else { return }
                self.agyHookGuards.removeValue(forKey: conv)
                self.agyRestoredGuardSnapshots.removeValue(forKey: conv)
                self.pruneAgyConversationMetadata(for: conv)
                guard self.saveAgyPersistentState() else { return }
            } else if self.hasActiveAgyHookGuard(conversation: conv) {
                return
            }
            self.agyObservedCleanSessions.insert(Self.agyCleanSessionKey(sessionID, conversation: conv))
        }
        agyIdleCheckTasks[sessionID] = (conv, generation, screenHash, task)
    }

    private func revokeAgyLeases(forConversation conversation: String) {
        let target = conversation.lowercased()
        var ids = Set<String>()
        for (id, entry) in agyActiveLeases where entry.conversation.lowercased() == target { ids.insert(id) }
        for (id, entry) in agyCorroborationTasks where entry.conversation.lowercased() == target { ids.insert(id) }
        for (_, entry) in agyVSCodePermits where entry.conversation.lowercased() == target { ids.insert(entry.sessionID) }
        for (id, session) in sessions where session.agent == .agy &&
            (session.providerID?.lowercased() == target || agyEvents[id]?.conversationId.lowercased() == target) {
            ids.insert(id)
        }
        for id in ids {
            automationRuntime.cancelScreenApprovals(id)
            revokeAgyLease(id)
        }
    }

    private func revokeAllAgyLeases() {
        let ids = Set(agyActiveLeases.keys)
            .union(agyCorroborationTasks.keys)
            .union(agyVSCodePermits.values.map(\.sessionID))
            .union(sessions.values.lazy.filter { $0.agent == .agy }.map(\.id))
        for id in ids {
            automationRuntime.cancelScreenApprovals(id)
            revokeAgyLease(id)
        }
    }

    private func encodeAgyPersistentSnapshot() throws -> (completed: String, unconfirmed: String, guards: String) {
        if agyApprovalReceipts.count > 500 {
            agyApprovalReceipts = Array(agyApprovalReceipts.suffix(500))
        }
        let encoder = JSONEncoder()
        let completed = String(decoding: try encoder.encode(agyApprovalReceipts), as: UTF8.self)
        let unconfirmed = String(decoding: try encoder.encode(Array(agyUnconfirmedReceipts).sorted()), as: UTF8.self)
        let guards = String(decoding: try encoder.encode(agyHookGuards), as: UTF8.self)
        return (completed, unconfirmed, guards)
    }

    private enum AgySealReadError: LocalizedError {
        case unreadable(String)
        case ownerPathLost(String)
        var errorDescription: String? {
            switch self {
            case .unreadable(let message), .ownerPathLost(let message): return message
            }
        }
    }

    private enum AgyUnsealFailedError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self { case .failed(let message): return message }
        }
    }

    private enum AgyDatabaseWriteOutcome: Sendable {
        case written(AgyPersistedTag)
        case failedAfterUnseal(diskTag: AgyPersistedTag?, error: Error)
        case failedBeforeUnseal(Error)
    }

    /// Two-phase atomic-CAS unlink-seal persistence for all `agy` durability state (receipts + hook guards).
    /// Callers must hold `agyOwnerLock`, `agyPersistenceWriteLock`, and non-blocking `tryWithAgyPersistenceFileLock`.
    /// Verifies permanent failure marker absence, clean seal generation, and cryptographic 6-key DB state
    /// (`agyStoreID`, `agyWriteNonce`, digest) inside `BEGIN IMMEDIATE` + `SQLITE_OPEN_READONLY` on-disk probe.
    /// NEVER unlinks `agy-hook-guard-clean` outside `compareAndSetAgyValues`'s `unsealBeforeWrite` callback.
    private nonisolated static func writeAgyDatabaseUnsealed(
        store: AuditStore,
        directory: URL,
        completed: String,
        unconfirmed: String,
        guards: String,
        expectedPreviousSeal: AgyPersistedTag?,
        expectedUnsealed: AgyPersistedTag?,
        requireExistingBaseline: Bool,
        allowedInitSentinelToken: String? = nil,
        allowedOwnerRunToken: String? = nil,
        ownerLock: AgyOwnerLock? = nil
    ) -> AgyDatabaseWriteOutcome {
        switch checkAgyMarkers(
            in: directory,
            allowedInitToken: allowedInitSentinelToken,
            allowedOwnerRunToken: allowedOwnerRunToken,
            ownerLock: ownerLock
        ) {
        case .clean:
            break
        case .foreignOrDirty:
            return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
        case .ownerPathLost(let msg):
            return .failedBeforeUnseal(AgySealReadError.ownerPathLost(msg))
        case .ioError(let msg):
            return .failedBeforeUnseal(AgySealReadError.unreadable(msg))
        }
        let sealURL = agyHookGuardCleanSealURL(in: directory)
        var statBuf = stat()
        let sealExists = lstat(sealURL.path, &statBuf) == 0
        if !sealExists && errno != ENOENT {
            return .failedBeforeUnseal(AgySealReadError.unreadable("agy 무결성 봉인 상태를 확인하지 못했습니다."))
        }
        let expectedTag: AgyPersistedTag?
        if requireExistingBaseline {
            if sealExists {
                let existingSeal: String
                do { existingSeal = try readAgyCleanSeal(at: sealURL) }
                catch { return .failedBeforeUnseal(AgySealReadError.unreadable(error.localizedDescription)) }
                guard let expected = expectedPreviousSeal, existingSeal == expected.digest else {
                    return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
                }
                expectedTag = expected
            } else {
                guard let expectedUnsealed else {
                    return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
                }
                expectedTag = expectedUnsealed
            }
        } else {
            guard !sealExists else {
                return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
            }
            expectedTag = nil
        }
        var didUnseal = false
        var unsealOwnerLost = false
        do {
            let outcome = try store.compareAndSetAgyValues(
                completed: completed,
                unconfirmed: unconfirmed,
                guards: guards,
                requireEmptyBaseline: !requireExistingBaseline,
                expectedStoreID: expectedTag?.storeID,
                expectedNonce: expectedTag?.writeNonce,
                expectedDigest: expectedTag?.digest,
                expectedFileIdentity: expectedTag?.fileIdentity,
                digestBuilder: { agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) },
                unsealBeforeWrite: {
                    switch checkAgyMarkers(
                        in: directory,
                        allowedInitToken: allowedInitSentinelToken,
                        allowedOwnerRunToken: allowedOwnerRunToken,
                        ownerLock: ownerLock
                    ) {
                    case .clean:
                        break
                    case .foreignOrDirty:
                        return .conflict
                    case .ownerPathLost(let msg):
                        unsealOwnerLost = true
                        return .unreadable(msg)
                    case .ioError(let msg):
                        return .unreadable(msg)
                    }
                    var innerStat = stat()
                    let innerExists = lstat(sealURL.path, &innerStat) == 0
                    if !innerExists && errno != ENOENT {
                        return .unreadable("agy 무결성 봉인 상태를 확인하지 못했습니다.")
                    }
                    if requireExistingBaseline {
                        if innerExists {
                            let currentSeal: String
                            do { currentSeal = try readAgyCleanSeal(at: sealURL) }
                            catch { return .unreadable(error.localizedDescription) }
                            guard let expectedTag, currentSeal == expectedTag.digest else {
                                return .conflict
                            }
                            if unlink(sealURL.path) == 0 || errno == ENOENT {
                                didUnseal = true
                                return .unsealed
                            }
                            return .failed("agy 무결성 봉인을 갱신하지 못했습니다.")
                        } else {
                            guard expectedUnsealed != nil else { return .conflict }
                            didUnseal = true
                            return .unsealed
                        }
                    } else {
                        guard !innerExists else { return .conflict }
                        didUnseal = true
                        return .unsealed
                    }
                }
            )
            switch outcome {
            case .updated(let storeID, let writeNonce, let digest, let fileDev, let fileIno):
                return .written(AgyPersistedTag(storeID: storeID, writeNonce: writeNonce, digest: digest, fileDev: fileDev, fileIno: fileIno))
            case .postCommitBusy(let storeID, let writeNonce, let digest, let fileDev, let fileIno):
                return .failedAfterUnseal(
                    diskTag: AgyPersistedTag(storeID: storeID, writeNonce: writeNonce, digest: digest, fileDev: fileDev, fileIno: fileIno),
                    error: AuditStore.StrictReadError.busy
                )
            case .conflict:
                return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
            case .unsealUnreadable(let message):
                return .failedBeforeUnseal(unsealOwnerLost ? AgySealReadError.ownerPathLost(message) : AgySealReadError.unreadable(message))
            case .unsealFailed(let message):
                return .failedBeforeUnseal(AgyUnsealFailedError.failed(message))
            }
        } catch {
            if didUnseal, let expectedTag {
                return .failedAfterUnseal(diskTag: expectedTag, error: error)
            }
            return .failedBeforeUnseal(error)
        }
    }

    private nonisolated static func writeAgyCleanSeal(directory: URL, digest: String) throws -> (dev: UInt64, ino: UInt64) {
        let sealURL = agyHookGuardCleanSealURL(in: directory)
        let tempSeal = directory.appendingPathComponent("agy-hook-guard-clean.\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tempSeal.path, contents: Data(digest.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw AppError.message("agy 무결성 봉인을 저장하지 못했습니다.")
        }
        defer { _ = unlink(tempSeal.path) }
        var tmpSt = stat()
        guard lstat(tempSeal.path, &tmpSt) == 0, (tmpSt.st_mode & S_IFMT) == S_IFREG else {
            throw AppError.message("agy 무결성 봉인 신원을 확인하지 못했습니다.")
        }
        let createdIdentity = (dev: UInt64(bitPattern: Int64(tmpSt.st_dev)), ino: UInt64(tmpSt.st_ino))
        // Use POSIX link(2) rather than rename(2) so a concurrently created external clean seal
        // fails atomically with EEXIST instead of being silently clobbered.
        if link(tempSeal.path, sealURL.path) != 0 {
            if errno == EEXIST {
                throw AgyPersistenceConflictError.externalUpdate
            }
            throw AppError.message("agy 무결성 봉인을 교체하지 못했습니다.")
        }
        return createdIdentity
    }

    /// Unlinks `sealURL` ONLY if the live path's `(st_dev, st_ino)` AND digest still match THIS call's
    /// freshly published seal (must be invoked while still holding owner/write/file/SQLite locks).
    private nonisolated static func unlinkAgySealIfMatching(
        at sealURL: URL,
        expectedIdentity: (dev: UInt64, ino: UInt64)?,
        expectedDigest: String
    ) {
        guard let expectedIdentity else { return }
        var curSt = stat()
        guard lstat(sealURL.path, &curSt) == 0,
              (curSt.st_mode & S_IFMT) == S_IFREG,
              UInt64(bitPattern: Int64(curSt.st_dev)) == expectedIdentity.dev,
              UInt64(curSt.st_ino) == expectedIdentity.ino,
              let currentDigest = try? readAgyCleanSeal(at: sealURL),
              currentDigest == expectedDigest else {
            return
        }
        _ = unlink(sealURL.path)
    }

    /// Publishes the clean seal ONLY while holding `.agy-owner.lock`, `.agy-persistence.lock`, and
    /// a `BEGIN IMMEDIATE` SQLite write lock that verifies both connection state and live
    /// `SQLITE_OPEN_READONLY` on-disk state match `(storeID, writeNonce, digest)` alongside marker absence,
    /// then re-verifies on-disk state and markers AFTER publishing (rolling back ONLY our verified inode+digest).
    private nonisolated static func publishVerifiedAgyCleanSeal(
        store: AuditStore,
        directory: URL,
        tag: AgyPersistedTag,
        allowedInitSentinelToken: String? = nil,
        removeInitSentinel: Bool = true,
        allowedOwnerRunToken: String? = nil,
        ownerLock: AgyOwnerLock? = nil
    ) throws {
        let sealURL = agyHookGuardCleanSealURL(in: directory)
        let initPendingURL = agyHookGuardInitPendingURL(in: directory)
        var publishedSealIdentity: (dev: UInt64, ino: UInt64)?
        let outcome = try store.sealAgyValuesIfMatching(
            expectedStoreID: tag.storeID,
            expectedNonce: tag.writeNonce,
            expectedDigest: tag.digest,
            expectedFileIdentity: tag.fileIdentity,
            digestBuilder: { agyCleanSealDigest(storeID: $0, writeNonce: $1, completed: $2, unconfirmed: $3, guards: $4) },
            verifyExternalMarkers: {
                var statBuf = stat()
                if lstat(sealURL.path, &statBuf) == 0 {
                    return false
                }
                if errno != ENOENT {
                    throw AgySealReadError.unreadable("agy 무결성 봉인 상태를 확인하지 못했습니다.")
                }
                switch checkAgyMarkers(
                    in: directory,
                    allowedInitToken: allowedInitSentinelToken,
                    allowedOwnerRunToken: allowedOwnerRunToken,
                    ownerLock: ownerLock
                ) {
                case .clean: return true
                case .foreignOrDirty: return false
                case .ownerPathLost(let msg): throw AgySealReadError.ownerPathLost(msg)
                case .ioError(let msg): throw AgySealReadError.unreadable(msg)
                }
            },
            publishSeal: {
                let identity = try writeAgyCleanSeal(directory: directory, digest: tag.digest)
                publishedSealIdentity = identity
                if removeInitSentinel, allowedInitSentinelToken != nil {
                    switch checkAgyMarkers(
                        in: directory,
                        allowedInitToken: allowedInitSentinelToken,
                        allowedOwnerRunToken: allowedOwnerRunToken,
                        ownerLock: ownerLock
                    ) {
                    case .clean:
                        break
                    case .foreignOrDirty:
                        unlinkAgySealIfMatching(at: sealURL, expectedIdentity: identity, expectedDigest: tag.digest)
                        throw AgyPersistenceConflictError.externalUpdate
                    case .ownerPathLost(let msg):
                        unlinkAgySealIfMatching(at: sealURL, expectedIdentity: identity, expectedDigest: tag.digest)
                        throw AgySealReadError.ownerPathLost(msg)
                    case .ioError(let msg):
                        unlinkAgySealIfMatching(at: sealURL, expectedIdentity: identity, expectedDigest: tag.digest)
                        throw AgySealReadError.unreadable(msg)
                    }
                    if unlink(initPendingURL.path) != 0 && errno != ENOENT {
                        unlinkAgySealIfMatching(at: sealURL, expectedIdentity: identity, expectedDigest: tag.digest)
                        throw AppError.message("agy 초기화 보류 표식을 정리하지 못했습니다.")
                    }
                }
            },
            verifyMarkersAfterSeal: {
                let allowedAfter = (!removeInitSentinel ? allowedInitSentinelToken : nil)
                switch checkAgyMarkers(
                    in: directory,
                    allowedInitToken: allowedAfter,
                    allowedOwnerRunToken: allowedOwnerRunToken,
                    ownerLock: ownerLock
                ) {
                case .clean: return true
                case .foreignOrDirty: return false
                case .ownerPathLost(let msg): throw AgySealReadError.ownerPathLost(msg)
                case .ioError(let msg): throw AgySealReadError.unreadable(msg)
                }
            },
            rollbackSealOnConflict: {
                unlinkAgySealIfMatching(at: sealURL, expectedIdentity: publishedSealIdentity, expectedDigest: tag.digest)
            }
        )
        guard outcome == .sealed else {
            throw AgyPersistenceConflictError.externalUpdate
        }
    }

    private func markAgyPersistenceFailed(_ message: String) {
        agyPersistenceDirty = true
        syncAgyGlobalHold()
        revokeAllAgyLeases()
        snapshot.health.agyHoldReason = message
        scheduleAgyPersistenceRetry()
    }

    private func markAgyExternalConflict(_ message: String) {
        agyReceiptStoreCorrupted = true
        agyInitReadWasContended = false
        agyPendingInitGuardOps.removeAll()
        agyPendingInitGuardOpsOwnerCount = 0
        agyOnlineRiskyConversations.removeAll()
        agyGuardRevisions.removeAll()
        agyRestoredGuardSnapshots.removeAll()
        if !agyHookGuards.isEmpty { agyHookGuards.removeAll() }
        pruneOrphanedEndedAgySessionKeys()
        agyPersistenceRetryTask?.cancel(); agyPersistenceRetryTask = nil
        agyInitRecoveryTask?.cancel(); agyInitRecoveryTask = nil
        syncAgyGlobalHold()
        revokeAllAgyLeases()
        snapshot.health.agyHoldReason = message
    }

    @discardableResult
    private func saveAgyPersistentState() -> Bool {
        agyPersistenceRevision &+= 1
        guard !agyReceiptStoreCorrupted, !agyInitReadWasContended else {
            syncAgyGlobalHold()
            revokeAllAgyLeases()
            return false
        }
        if agyPersistenceDirty {
            scheduleAgyPersistenceRetry()
            return false
        }
        do {
            let encoded = try encodeAgyPersistentSnapshot()
            let allowedInitToken = agyInitPendingSentinelToken
            let allowedOwnerToken = agyOwnerRunToken
            var committedTag: AgyPersistedTag?
            try agyOwnerLock.withOwnership(in: paths.directory) {
                try Self.tryWithLock(agyPersistenceWriteLock) {
                    try Self.tryWithAgyPersistenceFileLock(in: paths.directory) {
                        let outcome = Self.writeAgyDatabaseUnsealed(
                            store: store,
                            directory: paths.directory,
                            completed: encoded.completed,
                            unconfirmed: encoded.unconfirmed,
                            guards: encoded.guards,
                            expectedPreviousSeal: agyLastKnownCleanSeal,
                            expectedUnsealed: agyUnsealedStateBox.get(),
                            requireExistingBaseline: agyHookGuardsInitialized,
                            allowedInitSentinelToken: allowedInitToken,
                            allowedOwnerRunToken: allowedOwnerToken,
                            ownerLock: agyOwnerLock
                        )
                        switch outcome {
                        case .written(let tag):
                            agyUnsealedStateBox.set(tag)
                            try Self.publishVerifiedAgyCleanSeal(
                                store: store,
                                directory: paths.directory,
                                tag: tag,
                                allowedInitSentinelToken: allowedInitToken,
                                allowedOwnerRunToken: allowedOwnerToken,
                                ownerLock: agyOwnerLock
                            )
                            agyUnsealedStateBox.set(nil)
                            committedTag = tag
                        case .failedAfterUnseal(let diskTag, let error):
                            agyUnsealedStateBox.set(diskTag)
                            throw error
                        case .failedBeforeUnseal(let error):
                            throw error
                        }
                    }
                }
            }
            agyInitPendingSentinelToken = nil
            agyLastKnownCleanSeal = committedTag
            agyHookGuardsInitialized = true
            agyPersistenceDirty = false
            snapshot.health.agyHoldReason = nil
            syncAgyGlobalHold()
            agyPersistenceRetryTask?.cancel(); agyPersistenceRetryTask = nil
            return true
        } catch AgyOwnerLockError.busy {
            markAgyExternalConflict("다른 AutoApprove 인스턴스가 agy 영속 저장소를 사용 중입니다.")
            return false
        } catch AgyFileLockError.busy {
            // NEVER unlink `agy-hook-guard-clean` without holding `.agy-persistence.lock` + SQLite `BEGIN IMMEDIATE`!
            // First verify `.agy-owner.lock` is still intact at the live path; if the owner path was unlinked or
            // replaced while `.agy-persistence.lock` is contended, revoke our token, release the dead fd, and
            // durably write `agy-hook-guard-unsaved` at the live path so restart NEVER interprets absence/replacement as clean!
            let ownerSlot = agyOwnerLock.readSlotState(in: paths.directory)
            let ownerIntact: Bool
            if let activeToken = agyOwnerRunToken {
                if case .active(let current) = ownerSlot, current == activeToken {
                    ownerIntact = true
                } else {
                    ownerIntact = false
                }
            } else {
                switch ownerSlot {
                case .clean, .active: ownerIntact = true
                case .dirtyOrForeign, .pathLostOrReplaced, .ioError: ownerIntact = false
                }
            }
            if !ownerIntact {
                agyOwnerRunToken = nil
                agyOwnerLockBroken = true
                agyLastOwnActiveToken = nil
                agyOwnerLock.release()
                failClosedWithDurableAgyInvalidation(
                    "agy 소유 상태 파일 경로가 변경·삭제되어 안전을 위해 agy 자동 승인을 보류했습니다.",
                    payload: "owner_path_lost_busy\n"
                )
                return false
            }
            if agyHookGuardsInitialized {
                do {
                    try agyOwnerLock.withOwnership(in: paths.directory) {
                        let sealURL = Self.agyHookGuardCleanSealURL(in: paths.directory)
                        var statBuf = stat()
                        let exists = lstat(sealURL.path, &statBuf) == 0
                        if !exists {
                            if errno == ENOENT && agyUnsealedStateBox.get() != nil {
                                markAgyPersistenceFailed("agy 영속성 잠금이 사용 중입니다.")
                            } else {
                                failClosedWithDurableAgyInvalidation(
                                    "agy 무결성 봉인 상태를 확인하지 못했습니다.",
                                    payload: "seal_missing_busy\n"
                                )
                            }
                            return
                        }
                        let currentSeal: String
                        do {
                            currentSeal = try Self.readAgyCleanSeal(at: sealURL)
                        } catch {
                            failClosedWithDurableAgyInvalidation(
                                error.localizedDescription,
                                payload: "seal_unreadable_busy\n"
                            )
                            return
                        }
                        guard let prev = agyLastKnownCleanSeal, currentSeal == prev.digest else {
                            // External writer placed a different seal — preserve both external seal and DB
                            // while recording our own unsaved failure durably.
                            failClosedWithDurableAgyInvalidation(
                                "다른 인스턴스가 agy 무결성 봉인을 갱신했습니다.",
                                payload: "external_seal_busy\n"
                            )
                            return
                        }
                        markAgyPersistenceFailed("agy 영속성 잠금이 사용 중입니다.")
                    }
                } catch {
                    markAgyExternalConflict("다른 AutoApprove 인스턴스가 agy 영속 저장소를 사용 중입니다.")
                }
            } else {
                failClosedWithDurableAgyInvalidation(
                    "agy 영속성 잠금이 사용 중입니다.",
                    payload: "lock_busy_uninit\n"
                )
            }
            return false
        } catch AuditStore.StrictReadError.busy {
            // SQLite contention before/after transaction: first verify `.agy-owner.lock` is still intact at
            // the live path; otherwise revoke our token, release the dead fd, and durably write unsaved marker.
            if let activeToken = agyOwnerRunToken, !agyOwnerLock.isLiveActiveSlot(in: paths.directory, token: activeToken) {
                agyOwnerRunToken = nil
                agyOwnerLockBroken = true
                agyLastOwnActiveToken = nil
                agyOwnerLock.release()
                failClosedWithDurableAgyInvalidation(
                    "agy 소유 상태 파일 경로가 변경·삭제되어 안전을 위해 agy 자동 승인을 보류했습니다.",
                    payload: "owner_path_lost_sql_busy\n"
                )
                return false
            }
            markAgyPersistenceFailed("승인 기록 데이터베이스가 사용 중입니다.")
            return false
        } catch {
            if let sealErr = error as? AgySealReadError {
                // Transient/unreadable clean seal, marker I/O error, or lost owner lock path:
                // preserve any on-disk seal and DB while durably recording permanent failure at the live path.
                if case .ownerPathLost = sealErr {
                    agyOwnerRunToken = nil
                    agyOwnerLockBroken = true
                    agyLastOwnActiveToken = nil
                    agyOwnerLock.release()
                }
                failClosedWithDurableAgyInvalidation(
                    sealErr.localizedDescription,
                    payload: "seal_unreadable\n"
                )
                return false
            }
            if error is AgyUnsealFailedError {
                // SQLite already committed `agyHookGuardsInitialized = "seal_unremovable"`.
                markAgyExternalConflict(error.localizedDescription)
                return false
            }
            if error is AgyPersistenceConflictError || error is AuditStore.StrictReadError && {
                if case AuditStore.StrictReadError.identityMismatch = error { return true }
                return false
            }() {
                markAgyExternalConflict(error.localizedDescription)
                return false
            }
            if agyHookGuardsInitialized && agyUnsealedStateBox.get() == nil {
                // Previous clean seal could still be on disk; durably invalidate across restart.
                failClosedWithDurableAgyInvalidation(error.localizedDescription, payload: "save_failed_before_unseal\n")
                return false
            }
            markAgyPersistenceFailed(error.localizedDescription)
            return false
        }
    }

    /// Coalesced off-MainActor retry with exponential backoff so sustained DB or lock contention
    /// never blocks the shared MainActor on every 250ms screen tick.
    /// Detached tasks serialize with `agyPersistenceWriteLock` + non-blocking `flock`, open ONLY the
    /// existing DB without `SQLITE_OPEN_CREATE` (verifying `agyStoreID` + `agyWriteNonce` + digest
    /// inside `BEGIN IMMEDIATE` and via `SQLITE_OPEN_READONLY` on-disk probe), and only write SQLite;
    /// only the MainActor publishes the clean seal while holding `.agy-owner.lock` + `BEGIN IMMEDIATE`.
    private nonisolated static func tryWithLock<T>(_ lock: NSLock, _ body: () throws -> T) throws -> T {
        guard lock.try() else { throw AgyFileLockError.busy }
        defer { lock.unlock() }
        return try body()
    }

    private func scheduleAgyPersistenceRetry() {
        let runStop = agyPersistenceRunStop
        guard agyPersistenceDirty, !agyReceiptStoreCorrupted, !agyInitReadWasContended,
              !remoteInputStopped, !runStop.isHeld, agyPersistenceRetryTask == nil else { return }
        let dbPath = paths.database
        let directory = paths.directory
        let writeLock = agyPersistenceWriteLock
        let ownerLock = agyOwnerLock
        let unsealedBox = agyUnsealedStateBox
        let initialDelay = max(0.01, agyPersistenceRetryDelay)
        agyPersistenceRetryTask = Task { [weak self] in
            var backoff: TimeInterval = initialDelay
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000)) } catch { return }
                guard !Task.isCancelled, let self, !self.remoteInputStopped, !runStop.isHeld, self.agyPersistenceRunStop === runStop else { return }
                guard self.agyPersistenceDirty, !self.agyReceiptStoreCorrupted else {
                    self.agyPersistenceRetryTask = nil
                    return
                }
                let rev = self.agyPersistenceRevision
                let expectedSeal = self.agyLastKnownCleanSeal
                let requireExisting = self.agyHookGuardsInitialized
                let allowedInitToken = self.agyInitPendingSentinelToken
                let allowedOwnerToken = self.agyOwnerRunToken
                let encoded: (completed: String, unconfirmed: String, guards: String)
                do { encoded = try self.encodeAgyPersistentSnapshot() } catch {
                    self.snapshot.health.agyHoldReason = error.localizedDescription
                    backoff = min(15, backoff * 2)
                    continue
                }
                let beforeWrite = self.agyBeforeDetachedPersistenceWrite
                let beforeSeal = self.agyBeforeDetachedPersistenceSeal
                let outcome: AgyDatabaseWriteOutcome = await Task.detached(priority: .utility) {
                    beforeWrite?()
                    return writeLock.withLock {
                        guard !runStop.isHeld else { return .failedBeforeUnseal(CancellationError()) }
                        do {
                            // Hold `.agy-owner.lock` even for pre-start detached retries so a newer owner
                            // can never race with an unstarted instance's background DB write.
                            return try ownerLock.withOwnership(in: directory) {
                                try Self.tryWithAgyPersistenceFileLock(in: directory) {
                                    guard !runStop.isHeld else { return .failedBeforeUnseal(CancellationError()) }
                                    let expectedID = (unsealedBox.get() ?? expectedSeal)?.fileIdentity
                                    let detachedStore = try AuditStore.openExistingForAgy(path: dbPath, expectedIdentity: expectedID)
                                    guard !runStop.isHeld else { return .failedBeforeUnseal(CancellationError()) }
                                    let writeOutcome = Self.writeAgyDatabaseUnsealed(
                                        store: detachedStore,
                                        directory: directory,
                                        completed: encoded.completed,
                                        unconfirmed: encoded.unconfirmed,
                                        guards: encoded.guards,
                                        expectedPreviousSeal: expectedSeal,
                                        expectedUnsealed: unsealedBox.get(),
                                        requireExistingBaseline: requireExisting,
                                        allowedInitSentinelToken: allowedInitToken,
                                        allowedOwnerRunToken: allowedOwnerToken,
                                        ownerLock: ownerLock
                                    )
                                    // Record the on-disk unsealed tag atomically inside `writeLock` so an
                                    // overlapping `stop()` can never lose track of our own completed DB write.
                                    switch writeOutcome {
                                    case .written(let tag):
                                        unsealedBox.set(tag)
                                    case .failedAfterUnseal(let diskTag, _):
                                        unsealedBox.set(diskTag)
                                    case .failedBeforeUnseal:
                                        break
                                    }
                                    return writeOutcome
                                }
                            }
                        } catch AgyOwnerLockError.busy {
                            return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
                        } catch AuditStore.StrictReadError.identityMismatch {
                            return .failedBeforeUnseal(AgyPersistenceConflictError.externalUpdate)
                        } catch {
                            return .failedBeforeUnseal(error)
                        }
                    }
                }.value
                if case .written = outcome, let beforeSeal {
                    await Task.detached(priority: .utility) { beforeSeal() }.value
                }
                guard !Task.isCancelled, !self.remoteInputStopped, !runStop.isHeld, self.agyPersistenceRunStop === runStop, !self.agyReceiptStoreCorrupted else { return }
                switch outcome {
                case .failedAfterUnseal(_, let error):
                    self.snapshot.health.agyHoldReason = error.localizedDescription
                    backoff = min(15, backoff * 2)
                case .failedBeforeUnseal(let error):
                    if let sealErr = error as? AgySealReadError {
                        if case .ownerPathLost = sealErr {
                            self.agyOwnerRunToken = nil
                            self.agyOwnerLockBroken = true
                            self.agyLastOwnActiveToken = nil
                            self.agyOwnerLock.release()
                        }
                        self.failClosedWithDurableAgyInvalidation(
                            sealErr.localizedDescription,
                            payload: "retry_seal_unreadable\n"
                        )
                        return
                    }
                    if error is AgyPersistenceConflictError || error is AgyUnsealFailedError {
                        self.markAgyExternalConflict(error.localizedDescription)
                        return
                    }
                    self.snapshot.health.agyHoldReason = error.localizedDescription
                    backoff = min(15, backoff * 2)
                case .written(let tag):
                    guard self.agyPersistenceRevision == rev else {
                        // Newer in-memory state arrived during the detached write; leave the clean seal
                        // absent (fail-closed) and flush the latest snapshot promptly.
                        backoff = min(0.25, initialDelay)
                        continue
                    }
                    do {
                        try self.agyOwnerLock.withOwnership(in: directory) {
                            try Self.tryWithLock(writeLock) {
                                try Self.tryWithAgyPersistenceFileLock(in: directory) {
                                    guard !runStop.isHeld, self.agyPersistenceRunStop === runStop, self.agyPersistenceRevision == rev else {
                                        throw CancellationError()
                                    }
                                    try Self.publishVerifiedAgyCleanSeal(
                                        store: self.store,
                                        directory: directory,
                                        tag: tag,
                                        allowedInitSentinelToken: allowedInitToken,
                                        allowedOwnerRunToken: allowedOwnerToken,
                                        ownerLock: ownerLock
                                    )
                                    unsealedBox.set(nil)
                                }
                            }
                        }
                        self.agyInitPendingSentinelToken = nil
                        self.agyLastKnownCleanSeal = tag
                        self.agyHookGuardsInitialized = true
                        self.agyPersistenceDirty = false
                        self.snapshot.health.agyHoldReason = nil
                        self.syncAgyGlobalHold()
                        self.agyPersistenceRetryTask = nil
                        if !self.isAgyGloballyHeld {
                            let pendingConvs = self.allUnconfirmedAgyConversations()
                            if !pendingConvs.isEmpty { self.scheduleAgyReceiptReconciliation(conversations: pendingConvs) }
                        }
                        return
                    } catch {
                        if let sealErr = error as? AgySealReadError {
                            if case .ownerPathLost = sealErr {
                                self.agyOwnerRunToken = nil
                                self.agyOwnerLockBroken = true
                                self.agyLastOwnActiveToken = nil
                                self.agyOwnerLock.release()
                            }
                            self.failClosedWithDurableAgyInvalidation(
                                sealErr.localizedDescription,
                                payload: "retry_publish_marker_io\n"
                            )
                            return
                        }
                        if error is AgyPersistenceConflictError || error is AgyOwnerLockError {
                            self.markAgyExternalConflict(error.localizedDescription)
                            return
                        }
                        self.snapshot.health.agyHoldReason = error.localizedDescription
                        backoff = min(15, backoff * 2)
                    }
                }
            }
        }
    }

    private func hasAgyReservation(sessionID: String, requestIdentity: String) -> Bool {
        isAgyGloballyHeld ||
            agyScreenReservations[sessionID]?.keys.contains(requestIdentity) == true ||
            agyUnconfirmedReceipts.contains(requestIdentity) ||
            agyApprovalReceipts.contains(requestIdentity)
    }

    private func reserveAgyApproval(sessionID: String, requestIdentity: String, dispatchID: UUID) -> Bool {
        guard !isAgyGloballyHeld, agyUnconfirmedReceipts.count < 200,
              !hasAgyReservation(sessionID: sessionID, requestIdentity: requestIdentity) else { return false }
        agyUnconfirmedReceipts.insert(requestIdentity)
        guard saveAgyPersistentState() else {
            agyUnconfirmedReceipts.remove(requestIdentity)
            agyPersistenceRevision &+= 1
            return false
        }
        agyScreenReservations[sessionID, default: [:]][requestIdentity] = .inFlight(dispatchID)
        return true
    }

    private func finalizeAgyReservation(sessionID: String, dispatchID: UUID, delivered: Bool) {
        guard var entries = agyScreenReservations[sessionID] else { return }
        for (request, state) in entries where state == .inFlight(dispatchID) {
            entries[request] = delivered ? .delivered : .uncertain
        }
        agyScreenReservations[sessionID] = entries
    }

    private static func parseAgyRequestIdentity(_ requestIdentity: String) -> (conversation: String, step: Int)? {
        let parts = requestIdentity.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "agy", let step = Int(parts[2]), step >= 0 else { return nil }
        return (String(parts[1]), step)
    }

    private func isAgyRequestInFlight(_ requestIdentity: String) -> Bool {
        agyScreenReservations.values.contains { entries in
            if case .inFlight = entries[requestIdentity] { return true }
            return false
        }
    }

    private func hasUnconfirmedAgyReceipts(for conversation: String) -> Bool {
        agyUnconfirmedReceipts.contains { identity in
            guard let parsed = Self.parseAgyRequestIdentity(identity) else { return false }
            return parsed.conversation == conversation && !isAgyRequestInFlight(identity)
        }
    }

    private func allUnconfirmedAgyConversations() -> Set<String> {
        var result = Set<String>()
        for identity in agyUnconfirmedReceipts where !isAgyRequestInFlight(identity) {
            if let parsed = Self.parseAgyRequestIdentity(identity) {
                result.insert(parsed.conversation)
            }
        }
        return result
    }

    private func applyAgyReceiptGraduation(conversation: String, upToStepInclusive: Int?) -> Bool {
        guard !agyReceiptStoreCorrupted, !agyUnconfirmedReceipts.isEmpty else { return false }
        let matched = agyUnconfirmedReceipts.filter { identity in
            guard !isAgyRequestInFlight(identity),
                  let parsed = Self.parseAgyRequestIdentity(identity),
                  parsed.conversation == conversation else { return false }
            if let limit = upToStepInclusive { return parsed.step <= limit }
            return true
        }
        guard !matched.isEmpty else { return false }
        for identity in matched.sorted() {
            agyUnconfirmedReceipts.remove(identity)
            if !agyApprovalReceipts.contains(identity) { agyApprovalReceipts.append(identity) }
            for sessionID in Array(agyScreenReservations.keys) {
                guard let state = agyScreenReservations[sessionID]?[identity] else { continue }
                if case .inFlight = state { continue }
                agyScreenReservations[sessionID]?.removeValue(forKey: identity)
                if agyScreenReservations[sessionID]?.isEmpty == true {
                    agyScreenReservations.removeValue(forKey: sessionID)
                }
            }
        }
        return true
    }

    /// Graduates unconfirmed receipts belonging to `conversation` ONLY when proven completed
    /// (by `Stop(fullyIdle: true)` for that conversation or transcript progress past `step`).
    /// Works directly over persisted `agyUnconfirmedReceipts` so restored pre-restart entries
    /// can be reclaimed without losing replay protection.
    @discardableResult
    private func graduateAgyReceipts(conversation: String, upToStepInclusive: Int?) -> Bool {
        let wasAtCap = agyUnconfirmedReceipts.count >= 200
        guard applyAgyReceiptGraduation(conversation: conversation, upToStepInclusive: upToStepInclusive) else { return false }
        let saved = saveAgyPersistentState()
        if saved, wasAtCap, agyUnconfirmedReceipts.count < 200 {
            for (id, session) in sessions where session.agent == .agy && session.phase != .ended {
                scheduleScreenApproval(id)
            }
        }
        return saved
    }

    private var hasUnidentifiedActiveAgySession: Bool {
        liveAgyProcessKeys.contains { agyKnownConversation(for: $0) == nil }
    }

    private func scheduleAgyReceiptReconciliation(conversations: Set<String>) {
        guard !agyReceiptStoreCorrupted else { return }
        agyPendingReconcileConversations.formUnion(conversations)
        guard !agyPendingReconcileConversations.isEmpty, agyReceiptReconcileTask == nil else { return }
        let batch = agyPendingReconcileConversations
        agyPendingReconcileConversations.removeAll()
        let checkBound = agyCompletedStepBound
        let checkStaleInactive = agyConversationStaleInactive
        let allowStaleInactive = agyDiscoveryObserved && !hasUnidentifiedActiveAgySession && agyUnconfirmedReceipts.count >= 200
        let activeConvs = Set(liveAgyProcessKeys.compactMap { agyKnownConversation(for: $0) })
        agyReceiptReconcileTask = Task { [weak self] in
            let outcome: (bounds: [String: Int], staleInactive: Set<String>) = await Task.detached(priority: .utility) {
                var resolved: [String: Int] = [:]
                var staleInactive: Set<String> = []
                for conv in batch {
                    if Task.isCancelled { break }
                    if let bound = checkBound(conv) {
                        resolved[conv] = bound
                    } else if allowStaleInactive, !activeConvs.contains(conv), checkStaleInactive(conv) {
                        staleInactive.insert(conv)
                    }
                }
                return (resolved, staleInactive)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.agyReceiptReconcileTask = nil
            let wasAtCap = self.agyUnconfirmedReceipts.count >= 200
            var changed = false
            for (conv, bound) in outcome.bounds {
                if self.applyAgyReceiptGraduation(conversation: conv, upToStepInclusive: bound) {
                    changed = true
                }
            }
            // Only graduate stale-inactive conversations without a completion step when a full
            // process discovery has succeeded, EVERY live agy process has a known conversation ID,
            // AND 200-cap pressure still persists after proven completions.
            if self.agyDiscoveryObserved && !self.hasUnidentifiedActiveAgySession && self.agyUnconfirmedReceipts.count >= 200 {
                for conv in outcome.staleInactive where !self.isAgyConversationReferencedByActiveSession(conv) {
                    if self.applyAgyReceiptGraduation(conversation: conv, upToStepInclusive: nil) {
                        changed = true
                    }
                }
            }
            if changed {
                let saved = self.saveAgyPersistentState()
                if saved, wasAtCap, self.agyUnconfirmedReceipts.count < 200 {
                    for (id, session) in self.sessions where session.agent == .agy && session.phase != .ended {
                        self.scheduleScreenApproval(id)
                    }
                }
            }
            if !self.agyPendingReconcileConversations.isEmpty {
                self.scheduleAgyReceiptReconciliation(conversations: [])
            }
        }
    }

    @discardableResult
    private func releaseAgyReservation(sessionID: String, dispatchID: UUID) -> String? {
        guard var entries = agyScreenReservations[sessionID],
              let match = entries.first(where: { $0.value == .inFlight(dispatchID) })?.key else { return nil }
        entries.removeValue(forKey: match)
        agyScreenReservations[sessionID] = entries.isEmpty ? nil : entries
        agyUnconfirmedReceipts.remove(match)
        agyApprovalReceipts.removeAll { $0 == match }
        _ = saveAgyPersistentState()
        return match
    }

    private func releaseAgyVSCodePermit(actionID: String) {
        guard let entry = agyVSCodePermits.removeValue(forKey: actionID) else { return }
        entry.lease.detach(entry.permit)
        _ = entry.permit.revoke()
        if agyActiveLeases[entry.sessionID]?.lease == entry.lease {
            agyActiveLeases.removeValue(forKey: entry.sessionID)?.lease.revoke()
        }
    }

    private func revokeAgyLease(_ sessionID: String, cancelCorroboration: Bool = true) {
        agyActiveLeases.removeValue(forKey: sessionID)?.lease.revoke()
        for (actionID, entry) in agyVSCodePermits where entry.sessionID == sessionID {
            agyVSCodePermits.removeValue(forKey: actionID)
            entry.lease.detach(entry.permit)
            _ = entry.permit.revoke()
        }
        if cancelCorroboration {
            agyCorroborationTasks.removeValue(forKey: sessionID)?.task.cancel()
        }
    }

    private func clearAgyScreenApproval(_ sessionID: String, raw: String, generation: String? = nil, at now: Date) {
        let idle = AgyComposerReadiness.isEmpty(raw)
        if idle, let conv = sessions[sessionID]?.providerID ?? agyEvents[sessionID]?.conversationId {
            if hasUnconfirmedAgyReceipts(for: conv) {
                scheduleAgyReceiptReconciliation(conversations: [conv])
            }
            if let generation,
               (!isAgySessionClean(sessionID, conversation: conv) && !hasActiveAgyHookGuard(conversation: conv)) ||
               isAgyGuardRecoverableViaTranscriptIdle(conversation: conv, for: sessionID) {
                scheduleAgyIdleBoundaryCheck(sessionID: sessionID, conversation: conv, generation: generation, raw: raw)
            }
        }
        screens[sessionID]?.isCurrent = false
        screens[sessionID]?.scheduledID = nil
        sessions[sessionID]?.pendingSummary = nil
        sessions[sessionID]?.pendingRequestID = nil
        sessions[sessionID]?.pendingInTerminal = false
        sessions[sessionID]?.systemCommandRisk = nil
        if let hookEvent = agyEvents[sessionID] {
            if var current = sessions[sessionID], current.phase == .approval {
                applyAgyState(hookEvent, to: &current, forcePhase: true)
                sessions[sessionID] = current
                publish()
            }
        } else if let session = sessions[sessionID] {
            let next: SessionPhase = idle ? .idle : .unknown
            if session.phase != next {
                presentPhase(sessionID, ActivityObservation(phase: next, detail: idle ? "agy 입력 대기" : "agy 작업 상태를 확인하고 있습니다."), at: now)
                publish()
            }
        }
    }

    private func applyAgyState(_ event: AgyState, to session: inout AgentSession, forcePhase: Bool = false) {
        let previousConversation = session.providerID
        session.channel = .hook
        session.providerID = event.conversationId
        // Preserve active screen-corroborated approval / risk state while the 4-choice panel remains live.
        if !forcePhase,
           screens[session.id]?.isCurrent == true,
           session.phase == .approval,
           session.pendingRequestID != nil,
           previousConversation == event.conversationId {
            return
        }
        if previousConversation != event.conversationId {
            session.pendingSummary = nil
            session.pendingRequestID = nil
            session.pendingInTerminal = false
            session.systemCommandRisk = nil
            screens[session.id]?.isCurrent = false
            screens[session.id]?.scheduledID = nil
        }
        session.setPhase(event.isIdle ? .idle : .working,
                         detail: event.isIdle ? "agy 입력 대기" : "agy 작업 중")
    }

    var groupMCPIdentities: [String: GroupMCPIdentity] = [:]
    package var groupMCPClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    static let groupMCPIdentityLifetime: TimeInterval = 120
    static let missingCodexGroupIdentity = "로컬 대화 기록과 MCP 호출 정보로 이 터미널의 ID를 확인할 수 없습니다. 세션 ID 갱신을 실행하면 원래 탭의 새 /status 응답을 확인합니다."
    let sessionMetadataReads = SessionMetadataReads()
    let metadataObservations = SessionMetadataObservations()
    var groupIdentityObservationTask: Task<[SessionGroupLiveSession], Error>?
    var groupStatusQueries: Set<String> = []
    var groupClearOperations: [SessionGroupClearOperation]?
    let groupDeliveryChanges = RemoteTerminalChangeSignal()
    let groupClearChanges = RemoteTerminalChangeSignal()
    var groupClearWorkers: [String: Task<Void, Never>] = [:]
    var groupClearTask: Task<Void, Never>?
    var groupClearDiscoveryReady = false
    var tabLabelChanges: Set<String> = []
    var pendingTabLabels: [String: (token: UUID, write: @MainActor () async throws -> String)] = [:]
    var tabLabelRetries: [String: Task<Void, Never>] = [:]
    package var applyClearedCodexSettings: @Sendable (AgentSession, CodexReplyTarget, TerminalProfileExecutionSettings) async throws -> Void = { session, target, settings in
        try await Task.detached(priority: .userInitiated) {
            let connection = try CodexSessionModelOptions.clearConnection(session, target: target)
            try CodexSessionModelOptions.restoreAfterClear(target, cwd: session.cwd, settings: settings) {
                try connection.request($0, $1, classifyError: true)
            }
        }.value
    }
    public var groupClearInterval: TimeInterval = 2
    var profileGroupAttachments:[TerminalProfileGroupAttachment]=[]

    var backgroundJobMonitor: Task<Void,Never>?
    var jobSnapshots: [String:(server:String,at:Date,count:Int,complete:Bool,ids:Set<String>)] = [:]
    var jobReads = Set<String>()
    var jobStops = Set<String>()
    var jobExitObservers: [String:BackgroundJobExitObservation] = [:]
    package var groupJobProvider = GroupJobProvider.codex

    var lastQueueScan = Date.distantPast
    var nextQueuedClearProbe: [String: Date] = [:]

    enum GroupReceiptEvidence { case received, lost, unknown }

#if DEBUG
    /// Native previews show group rows without live conversation identities. Not in release builds.
    public func setSessionGroupBadgesForPreview(_ badges: [String: SessionGroupBadge]) {
        groupBadgeTask?.cancel(); groupBadgeTask = nil
        sessionGroupBadges = badges; groupBadgeRefreshedAt = Date(); publish()
    }
#endif

    var lastMissingReportCheck = Date.distantPast

    public func remoteAction(_ object: JSONObject) async throws -> JSONObject {
        guard let action = object["action"] as? String else { throw RemoteHTTPError(400, "동작을 지정해주세요.") }
        if action == "replyWebQuestion" {
            guard let id = object["questionID"] as? String else { throw RemoteHTTPError(400, "질문을 지정해주세요.") }
            try webQuestions.answer(id, answers: object["answers"]); return ["ok": true]
        }
        if action == "stopScreenShare" {
            guard let id = object["shareID"] as? String else { throw RemoteHTTPError(400, "공유를 지정해주세요.") }
            try testScreens.stop(id); return ["ok": true]
        }
        if action == "startScreenShare" {
            guard webStatus.ready else { throw RemoteHTTPError(409, "Mac에서 웹 접속을 켠 뒤 공유해주세요.") }
            let share = try await testScreens.start(["scope": "display", "durationSeconds": 600], owner: "web")
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            return ["share": try JSONSerialization.jsonObject(with: encoder.encode(share))]
        }
        if action == "pause" {
            guard let paused = object["paused"] as? Bool else { throw RemoteHTTPError(400, "일시정지 값을 지정해주세요.") }
            try setPaused(paused); return ["paused": snapshot.paused]
        }
        if action == "resetAllAutomation" {
            let result = try resetAllAutomation()
            return ["ok": true, "allSessions": true, "sessionCount": result.sessionCount,
                    "cancelledTasks": result.cancelledTasks, "awaitingDelivery": result.awaitingDelivery,
                    "automatic": result.automatic, "paused": result.paused, "message": result.message]
        }
        if action == "questionDelay" {
            guard let seconds = object["seconds"] as? Int else { throw RemoteHTTPError(400, "대기 시간을 지정해주세요.") }
            try setQuestionNotificationDelay(seconds); return ["seconds": snapshot.questionNotificationDelay]
        }
        if action == "codexProgressRecovery" {
            guard let enabled=object["enabled"] as? Bool else {throw RemoteHTTPError(400,"진척 확인 설정을 지정해주세요.")}
            try setCodexProgressRecoveryEnabled(enabled);return ["ok":true,"enabled":enabled]
        }
        if action == "mouseActivity" {
            guard let enabled = object["enabled"] as? Bool else { throw RemoteHTTPError(400, "마우스 신호 설정을 지정해주세요.") }
            try setMouseActivity(enabled)
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            return ["mouseActivity": try JSONSerialization.jsonObject(with: encoder.encode(mouseActivity.status))]
        }
        guard let id = object["sessionID"] as? String, let session = sessions[id],
              session.phase != .ended || ["cancelCapacity","read"].contains(action) else { throw RemoteHTTPError(404, "세션이 종료되었거나 찾을 수 없습니다.") }
        if codexAccountInputHeld(id), ["sendMessage", "replyTerminalQuestion", "resumeGoal", "approve", "approveOnce", "resume", "recover", "checkProgress"].contains(action) {
            throw RemoteHTTPError(409, Self.codexAccountHoldMessage, diagnostics: ["delivery": "not_started"])
        }
        if ["osPermissionPolicy","assignOSPermission","removeOSPermissionTarget","acknowledgeOSPermission","respondOSPermission"].contains(action) {
            guard object["policyRevision"] as? String == (session.osPermissionPolicy?.revision ?? "initial"),
                  try remoteProcessVerifier(session) else {
                throw RemoteHTTPError(409,"OS 권한 정책이나 원래 실행이 바뀌었습니다. 최신 상태를 확인한 뒤 다시 선택해주세요.",diagnostics:["delivery":"not_started"])
            }
        }
        switch action {
        case "resumeGoal","cancelGoal": return try await changeCodexGoal(session,object:object,action:action=="resumeGoal" ? .resume:.cancel)
        case "resetAutomation":
            let result = try resetAutomation(id)
            return ["ok": true, "sessionCount": result.sessionCount, "cancelledTasks": result.cancelledTasks,
                    "awaitingDelivery": result.awaitingDelivery, "automatic": result.automatic,
                    "paused": result.paused, "message": result.message]
        case "clearQueuedInputs":
            guard session.agent == .codex, let thread = object["threadID"] as? String,
                  let supplied = object["queueIDs"] as? [String], !supplied.isEmpty, supplied.count <= 100,
                  Set(supplied).count == supplied.count, supplied.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
                  clearingCodexQueues.insert(id).inserted else { throw RemoteHTTPError(409, "삭제할 대기 입력 목록을 다시 확인해주세요.") }
            defer { clearingCodexQueues.remove(id) }
            let target = try await questionTransport.prepareQueue(session, thread)
            guard target.queueAvailable else { throw RemoteHTTPError(409, CodexQueueTransport.unavailableReason) }
            guard thread == target.threadID else { throw RemoteHTTPError(409, "Codex 대화가 바뀌었습니다. 현재 대기 입력을 다시 확인해주세요.") }
            try validateCodexQueueSession(session, threadID: target.threadID)
            try await codexQueue.validate(target, session.cwd)
            let current = try await codexQueue.list(target), pending = Set(current.map(\.id))
            try validateCodexQueueSession(session, threadID: target.threadID)
            let ids = supplied.filter { pending.contains($0) }
            var event = AuditEvent(sessionID: id, summary: "Codex 대기 입력 \(ids.count)개 삭제", outcome: "대기 입력 삭제 확인 중", source: "웹 대기 입력", context: AuditContext(session: session))
            guard log(event) else { throw RemoteHTTPError(409, "삭제 내역을 저장하지 못했습니다.") }
            var removed = 0
            do {
                try validateCodexQueueSession(session, threadID: target.threadID)
                try await codexQueue.validate(target, session.cwd)
                let result = try await codexQueue.delete(target, ids)
                removed = result.removed.count
                let removedIDs = Set(result.removed)
                for question in sessions[id]?.questions ?? [] where question.reply?.queueID.map({ removedIDs.contains($0) }) == true {
                    questionAutomationOverrides[question.id] = .cancelled; cancelAutomaticQuestionReply(question.id)
                    try store.set("questionAutomation:" + question.id, QuestionAutomation.Phase.cancelled.rawValue)
                    try setReply(QuestionReply(phase: .cancelled, answer: question.reply?.answer ?? "", message: "대기 입력을 삭제해 답변 전달을 취소했습니다. 필요하면 다시 답변해주세요."), sessionID: id, question: question, persist: true)
                }
                if let error = result.error { throw AppError.message(error) }
                event.outcome = "대기 입력 \(removed)개 삭제"; _ = log(event)
                return ["ok": true, "removed": removed, "skipped": supplied.count - removed]
            } catch {
                event.outcome = "대기 입력 \(removed)개 삭제 · 나머지 확인 필요"; _ = log(event)
                throw RemoteHTTPError(503, "\(removed)개를 삭제한 뒤 중단되었습니다. 대기 입력 목록을 새로고침해주세요. \(error.localizedDescription)")
            }
        case "automatic":
            guard let enabled = object["enabled"] as? Bool else { throw RemoteHTTPError(400, "자동 승인 값을 지정해주세요.") }
            try setAutomatic(id, enabled: enabled)
        case "checkCodexProgress": try requestCodexProgressCheck(id)
        case "osPermissionPolicy":
            guard let values=object["allowed"] as? [String],values.count<=OSPermissionKind.allCases.count else {throw RemoteHTTPError(400,"허용할 OS 권한 종류를 지정해주세요.")}
            let allowed=values.compactMap(OSPermissionKind.init(rawValue:))
            guard allowed.count==values.count,!allowed.contains(.authentication) else {throw RemoteHTTPError(400,"지원하지 않는 OS 권한 종류입니다. Mac 사용자 인증은 직접 처리해주세요.")}
            try setOSPermissionPolicy(id,allowed:allowed)
        case "assignOSPermission":
            guard let request=object["permissionID"] as? String,let token=object["permissionToken"] as? String,let remember=object["remember"] as? Bool else {throw RemoteHTTPError(400,"원래 OS 요청과 등록 범위를 확인해주세요.")}
            try assignOSPermission(id,requestID:request,token:token,remember:remember)
        case "removeOSPermissionTarget":
            guard let target=object["targetID"] as? String else {throw RemoteHTTPError(400,"등록 앱을 지정해주세요.")}
            try removeOSPermissionTarget(id,targetID:target)
        case "acknowledgeOSPermission":
            guard let request=object["permissionID"] as? String,let token=object["permissionToken"] as? String else {throw RemoteHTTPError(400,"원래 OS 요청을 확인해주세요.")}
            try acknowledgeOSPermission(id,requestID:request,token:token)
        case "respondOSPermission":
            guard let request=object["permissionID"] as? String,let token=object["permissionToken"] as? String,let button=object["buttonID"] as? String else {throw RemoteHTTPError(400,"원래 OS 요청과 선택한 버튼을 확인해주세요.")}
            try respondOSPermission(id,requestID:request,token:token,buttonID:button)
        case "cancelCodexProgress": cancelCodexProgressCheck(id)
        case "reveal": _ = try await reveal(session)
        case "read": try markNotificationsRead(id, interruptionID: object["interruptionID"] as? String)
        case "claudeApprove", "claudeRelease":
            guard let request = object["requestIDForApproval"] as? String else { throw RemoteHTTPError(400, "승인 요청을 지정해주세요.") }
            if action == "claudeApprove" { try answerClaudeApproval(sessionID: id, requestID: request) }
            else { try releaseClaudeApproval(sessionID: id, requestID: request) }
        case "replyQuestion":
            guard let question = object["questionID"] as? String, let answer = object["answer"] as? String else { throw RemoteHTTPError(400, "질문과 답변을 지정해주세요.") }
            try await replyToQuestion(sessionID: id, questionID: question, answer: answer)
            return ["ok": true, "message": sessions[id]?.questions.first(where: { $0.id == question })?.reply?.message ?? "답변을 전달했습니다."]
        case "cleanPastQuestions", "restorePastQuestions":
            return try cleanPastQuestions(sessionID:id,object:object,restore:action == "restorePastQuestions")
        case "replyTerminalQuestion": return try await replyTerminalQuestion(session, object: object)
        case "replyClaudeQuestions":
            guard let request = object["requestIDForApproval"] as? String else { throw RemoteHTTPError(400, "질문 요청을 지정해주세요.") }
            try replyClaudeQuestions(sessionID: id, requestID: request, answers: object["answers"])
        case "beginClaudeQuestion":
            guard let request = object["requestIDForApproval"] as? String,
                  let pending = liveClaudeHooks[request], pending.request.sessionID == id, pending.receipt.response == nil else {
                throw RemoteHTTPError(409, "질문이 이미 처리되었습니다.")
            }
            try store.set("claudeQuestionEditing:" + request, "true")
            var editing = pending; editing.questionEditing = true; liveClaudeHooks[request] = editing
            publish()
        case "sendMessage":
            if object["transport"] as? String == "terminal" { return try await sendOriginalTerminalMessage(session, object: object) }
            guard session.agent == .codex, let message = object["text"] as? String,
                  !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, message.utf8.count <= 32_000, !message.contains("\0") else {
                throw RemoteHTTPError(400, "Codex 메시지를 32,000바이트 이내로 입력해주세요.")
            }
            guard !sendingMessages.contains(id), !remoteInputStopped else { throw RemoteHTTPError(409, "메시지를 전달하고 있습니다. 결과를 확인해주세요.", diagnostics: ["delivery": "not_started"]) }
            if TerminalSlashCommand.commandName(in: message) != nil {
                var request = object
                if request["revision"] == nil {
                    request["revision"] = try await remoteTerminal(sessionID: id, realtime: true, textOnly: true, requireFresh: true).revision
                }
                // The message queue can store slash text but only the attached CLI can dispatch it.
                return try await sendOriginalTerminalMessage(session, object: request, textOnly: true, backgroundOnly: true) { _ in
                    guard !self.codexAccountInputHeld(id) else { throw RemoteHTTPError(409, "Codex 계정 전환이 끝나면 명령을 보낼 수 있습니다.") }
                    if let selection = object["threadID"] {
                        guard let thread = selection as? String, let selected = UUID(uuidString: thread) else {
                            throw RemoteHTTPError(400, "연결한 Codex 대화를 다시 선택해주세요.")
                        }
                        let live = try await self.questionTransport.prepareMessage(session)
                        guard UUID(uuidString: live.threadID) == selected else {
                            throw RemoteHTTPError(409, "선택한 대화가 현재 터미널에 연결되어 있어야 명령을 실행할 수 있습니다.")
                        }
                        try self.validateCodexQueueSession(session, threadID: live.threadID)
                    }
                }
            }
            sendingMessages.insert(id); defer { sendingMessages.remove(id) }
            let target: CodexReplyTarget
            do { if let value = object["threadID"] {
                guard let thread = value as? String, UUID(uuidString: thread) != nil else { throw RemoteHTTPError(400, "연결한 Codex 대화를 다시 선택해주세요.") }
                target = try await questionTransport.prepareQueue(session, thread)
                guard target.threadID == thread else { throw RemoteHTTPError(409, "Codex 대화가 바뀌었습니다. 다시 연결해주세요.") }
                try validateCodexQueueSession(session, threadID: thread)
                try await codexQueue.validate(target, session.cwd)
                try validateCodexQueueSession(session, threadID: thread)
            } else { target = try await questionTransport.prepareMessage(session) } }
            catch { throw RemoteHTTPError((error as? RemoteHTTPError)?.status ?? 409, error.localizedDescription, diagnostics: ["delivery": "not_started"]) }
            guard !remoteInputStopped, !codexAccountInputHeld(id), let current = sessions[id], current.phase != .ended,
                  current.pid == session.pid, current.started == session.started, current.tty == session.tty,
                  questionThreadBySession[id] == nil || questionThreadBySession[id] == target.threadID else {
                throw RemoteHTTPError(409, "Codex 대화가 바뀌었습니다. 현재 대화를 확인해주세요.", diagnostics: ["delivery": "not_started"])
            }
            var event = AuditEvent(sessionID: id, summary: String(message.prefix(200)), outcome: "메시지 전달 확인 중", source: "웹 메시지", context: AuditContext(session: session), answer: message)
            guard log(event) else { throw RemoteHTTPError(409, "메시지 전달 내역을 저장하지 못했습니다.", diagnostics: ["delivery": "not_started"]) }
            do {
                if object["threadID"] != nil { try validateCodexQueueSession(session, threadID: target.threadID) }
                let receipt = try await questionTransport.send(target, message)
                event.outcome = "메시지 대기열 등록"; _ = log(event)
                return ["ok": true, "queueID": receipt, "message": "Codex 메시지 대기열에 등록했습니다."]
            } catch {
                event.outcome = "메시지 접수 결과 미확인"; _ = log(event); throw error
            }
        case "cancelQuestion":
            guard let question = object["questionID"] as? String else { throw RemoteHTTPError(400, "질문을 지정해주세요.") }
            try cancelQuestionAutomaticReply(sessionID: id, questionID: question)
        case "beginQuestion":
            guard let question = object["questionID"] as? String else { throw RemoteHTTPError(400, "질문을 지정해주세요.") }
            try beginQuestionReply(sessionID: id, questionID: question)
        case "cancelCapacity": cancelCapacityResume(id)
        default: throw RemoteHTTPError(400, "지원하지 않는 동작입니다.")
        }
        if ["osPermissionPolicy","assignOSPermission","removeOSPermissionTarget","acknowledgeOSPermission","respondOSPermission"].contains(action) {
            let encoder=JSONEncoder();encoder.dateEncodingStrategy = .iso8601
            return ["ok":true,"sessionID":id,"osPermissionPolicy":try JSONSerialization.jsonObject(with:encoder.encode(sessions[id]?.osPermissionPolicy ?? OSPermissionPolicy())),
                    "osPermissions":try JSONSerialization.jsonObject(with:encoder.encode(snapshot.osPermissions ?? OSPermissionMonitorStatus()))]
        }
        return ["ok": true]
    }

    public func remoteCodexConversations(sessionID: String) async throws -> RemoteCodexConversations {
        guard let session = sessions[sessionID], session.agent == .codex, session.phase != .ended, session.cwd.hasPrefix("/") else { throw RemoteHTTPError(409, "Codex 실행과 작업 폴더를 확인해주세요.") }
        let target = try await questionTransport.queueHome(session)
        try validateCodexQueueSession(session, threadID: nil)
        if !target.queueAvailable { return RemoteCodexConversations(sessionID: sessionID, items: [], available: false, unavailableReason: CodexQueueTransport.unavailableReason) }
        let items = try await liveConversations(target, cwd: session.cwd)
        try validateCodexQueueSession(session, threadID: nil)
        return RemoteCodexConversations(sessionID: sessionID, items: items)
    }

    public func remoteCodexHistory(sessionID:String,threadID:String?=nil,cursor:String?=nil) async throws -> CodexConversationPage {
        guard let session=sessions[sessionID],session.agent == .codex,session.phase != .ended else {throw RemoteHTTPError(404,"실행 중인 Codex 세션을 선택해주세요.")}
        guard threadID.map({UUID(uuidString:$0) != nil}) ?? true,
              cursor.map({!$0.isEmpty && $0.utf8.count<=8192}) ?? true,cursor==nil || threadID != nil else {throw RemoteHTTPError(400,"대화와 기록 위치를 다시 확인해주세요.")}
        try validateCodexQueueSession(session,threadID:nil)
        let target:CodexReplyTarget
        var matchedName:String?
        if let threadID {target=try await questionTransport.prepareQueue(session,threadID)}
        else {
            do {target=try await questionTransport.prepareMessage(session)}
            catch {
                guard let match = try await currentNamedConversation(session) else {
                    throw RemoteHTTPError(409,"이 세션의 Codex 대화를 확정하지 못했습니다. 확인할 대화를 선택해주세요.")
                }
                matchedName = match.name
                target=try await questionTransport.prepareQueue(session,match.id)
                guard target.home==match.home,target.threadID==match.id else {throw RemoteHTTPError(409,"Codex 대화 연결이 바뀌었습니다.")}
            }
        }
        guard UUID(uuidString:target.threadID) != nil,threadID==nil || target.threadID==threadID else {throw RemoteHTTPError(409,"원래 Codex 대화를 다시 선택해주세요.")}
        try validateCodexQueueSession(session,threadID:target.threadID)
        var result=try await codexConversation.read(target,session.cwd,cursor)
        try validateCodexQueueSession(session,threadID:target.threadID)
        guard result.threadID==target.threadID,matchedName==nil || CodexProfileConversationBinding.terminalName(sessions[sessionID]?.terminalTitle,cwd:session.cwd)==matchedName else {throw RemoteHTTPError(409,"기록을 읽는 동안 Codex 대화가 바뀌었습니다.")}
        result.sessionID=sessionID
        return result
    }

    public func remoteCodexQueue(sessionID: String, threadID: String? = nil) async throws -> RemoteCodexQueue {
        guard let session = sessions[sessionID], session.agent == .codex, session.phase != .ended else {
            throw RemoteHTTPError(404, "Codex 세션이 종료되었거나 찾을 수 없습니다.")
        }
        let target: CodexReplyTarget
        if let threadID { target = try await questionTransport.prepareQueue(session, threadID) }
        else { target = try await questionTransport.prepareMessage(session) }
        try validateCodexQueueSession(session, threadID: target.threadID)
        if !target.queueAvailable { return RemoteCodexQueue(sessionID: sessionID, threadID: target.threadID, items: [], available: false, unavailableReason: CodexQueueTransport.unavailableReason) }
        if threadID != nil { try await codexQueue.validate(target, session.cwd) }
        let items = try await codexQueue.list(target)
        try validateCodexQueueSession(session, threadID: target.threadID)
        return RemoteCodexQueue(sessionID: sessionID, threadID: target.threadID, items: items)
    }

    func validateCodexQueueSession(_ session: AgentSession, threadID: String?) throws {
        guard !remoteInputStopped, let current = sessions[session.id], current.phase != .ended,
              current.pid == session.pid, current.started == session.started, current.tty == session.tty, current.cwd == session.cwd,
              threadID == nil || questionThreadBySession[session.id] == nil || questionThreadBySession[session.id] == threadID,
              session.id == "process:\(session.pid):\(session.started)",
              try remoteProcessVerifier(session) else {
            throw RemoteHTTPError(409, "Codex 실행이나 대화가 바뀌었습니다. 현재 목록을 다시 확인해주세요.")
        }
    }

    func ownerID(_ id: String) -> String? {
        var current = id, seen = Set<String>()
        while seen.insert(current).inserted {
            guard let session = sessions[current], session.phase != .ended else { return nil }
            guard let parent = claudeParents[current] else { return current }
            current = parent
        }
        return nil
    }

    func effectiveAutomatic(_ id: String, fallback: AgentSession? = nil) -> Bool {
        if claudeParents[id] != nil {
            guard !parentSaveFailed, let owner = ownerID(id) else { return false }
            return sessions[owner]?.automatic == true
        }
        return (sessions[id] ?? fallback)?.automatic == true
    }

    private func groupIDs(_ id: String) -> [String] {
        guard let root = ownerID(id) else { return sessions[id] == nil ? [] : [id] }
        return sessions.keys.filter { $0 == root || ownerID($0) == root }.sorted()
    }

    private func hasBackgroundChildren(_ id: String) -> Bool {
        guard let root = sessions[id], root.phase != .ended else { return false }
        if claudeParents.count <= sessions.count {
            // The registry flattens verified child links to the live owner.
            // Scan that small index instead of allocating an ownerID cycle set
            // for every unrelated process session on each screen frame.
            return claudeParents.contains { child, owner in
                guard owner == id, let session = sessions[child], session.phase != .ended else { return false }
                return true
            }
        }
        // Persisted parent links can outlive discovery. Avoid scanning a much
        // larger historical index when the current session inventory is smaller.
        return sessions.keys.contains { $0 != id && ownerID($0) == id }
    }

    func reconcileClaudeParents(registrations: [ClaudeSessionRegistration]) {
        registeredBackgroundClaude = Set(registrations.lazy.filter { $0.kind == "bg" }.map(\.processID))
        let found = ClaudeSessionRegistry.parents(sessions: Array(sessions.values), records: records, registrations: registrations)
        let next = claudeParents.merging(found) { _, new in new }
        guard next != claudeParents || parentSaveFailed else { return }
        claudeParents = next
        for parent in Set(found.values) where screens[parent] != nil {
            if sessions[parent]?.channel != .hook {
                clearScreen(parent, keepRemote: false)
                sessions[parent]?.setPhase(.unknown, detail: "메인·백그라운드 상태를 함께 확인합니다.")
            } else { screens.removeValue(forKey: parent) }
        }
        do {
            try store.set("claudeParents", String(decoding: try JSONEncoder().encode(next), as: UTF8.self))
            parentSaveFailed = false
        } catch { parentSaveFailed = true }
    }

    func groupDisplayPhase(_ session: AgentSession, observation: SessionGroupLiveSession?) -> SessionPhase {
        let projected = session.agent == .codex ? projectCodexActivity(session, conversationID: observation?.conversationID) : projectClaudeActivity(session, observation: observation)
        if [.idle, .unknown].contains(projected.phase),
           projected.backgroundMonitoring == true || observation?.claudeRegisteredStatus == "shell" {
            return .working
        }
        return projected.phase
    }

    private func projectClaudeActivity(_ session: AgentSession, observation: SessionGroupLiveSession? = nil) -> AgentSession {
        guard session.agent == .claude else { return session }
        let evidence = [observation?.claudeRegisteredActivity, claudeInteractiveActivity[session.id]]
            .compactMap { $0 }.filter { $0.providerID.caseInsensitiveCompare(observation?.conversationID ?? session.providerID ?? "") == .orderedSame }
            .max { $0.changedAt < $1.changedAt }
        return session.projectedClaudeActivity(evidence, lastHook: claudeHookObservedAt[session.id])
    }

    private func projectCodexActivity(_ value: AgentSession, conversationID: String? = nil) -> AgentSession {
        guard value.agent == .codex, value.phase != .ended else { return value }
        var value = value
        if value.terminal == .terminal {
            value.codexApprovalConflict = hasCodexApprovalConflict(value)
            value.codexApprovalMonitoring = codexApprovalDaemon.monitors(value.id) &&
                statusTarget(value).map(codexStatusObserver.verifies) == true
        }
        guard value.codexActivity != nil || value.codexApprovalBinding != nil else { return value }
        let identity = groupConversationStarts[value.id]
        let since = max(Date().addingTimeInterval(-15), identity?.since ?? .distantPast)
        var terminal: ActivityObservation?
        var terminalAt: Date?
        if remoteCanRead(value), foregroundCodexSessions.contains(value.id) {
            let monitored = screenObservedAt[value.id] ?? .distantPast
            if let read = groupReadScreens[value.id], read.observedAt >= since, read.observedAt > monitored {
                terminal = read.activity
                terminalAt = read.observedAt
            } else if monitored >= since {
                terminalAt = monitored
                terminal = ActivityObservation(phase: value.phase, detail: value.activityDetail ?? value.phase.title, monitoring: value.backgroundMonitoring == true)
            }
        }
        return value.projectedCodexActivity(conversationID: conversationID ?? identity?.id, terminal: terminal, terminalAt: terminalAt)
    }

    private func presentedSessions() -> [AgentSession] {
        // Most installs have no verified Claude parent/child relationships.
        // In that common case the ownership graph cannot alter any row, so skip
        // building active-ID, owner, and child indexes for every publication.
        if claudeParents.isEmpty { return sessions.values.map { projectClaudeActivity($0) } }
        // Persisted links can outlive their child process. When no linked child
        // is active, the graph is irrelevant; preserve only the old projection's
        // behavior of disabling automatic mode on ended child rows.
        if !claudeParents.keys.contains(where: { child in
            guard let session = sessions[child] else { return false }
            return session.phase != .ended
        }) {
            return sessions.values.map { value in
                guard value.phase == .ended, claudeParents[value.id] != nil else { return projectClaudeActivity(value) }
                var endedChild = value
                endedChild.automatic = false
                return endedChild
            }
        }
        // Resolve ownership once per publication, reusing each traversed chain.
        // Most sessions have no parent and need no temporary Set allocation.
        let activeIDs = Set(sessions.values.lazy.filter { $0.phase != .ended }.map(\.id))
        var owners: [String: String] = [:], unresolved = Set<String>()
        for id in sessions.keys {
            guard activeIDs.contains(id) else { continue }
            if claudeParents[id] == nil { owners[id] = id; continue }
            guard owners[id] == nil, !unresolved.contains(id) else { continue }
            var current = id, path: [String] = [], seen = Set<String>()
            var owner: String?
            while true {
                guard activeIDs.contains(current) else { break }
                if let cached = owners[current] { owner = cached; break }
                guard !unresolved.contains(current), seen.insert(current).inserted else { break }
                path.append(current)
                guard let parent = claudeParents[current] else { owner = current; break }
                current = parent
            }
            if let owner {
                for member in path { owners[member] = owner }
            } else { unresolved.formUnion(path) }
        }
        var raw: [AgentSession] = []
        raw.reserveCapacity(sessions.count)
        var childrenByOwner: [String: [AgentSession]] = [:]
        for value in sessions.values {
            var session = projectClaudeActivity(value)
            if claudeParents[value.id] != nil {
                session.automatic = !parentSaveFailed && owners[value.id].flatMap { sessions[$0]?.automatic } == true
            }
            if claudeParents[value.id] != nil && owners[value.id] == nil && value.phase != .ended {
                session.detail = "메인 세션이 종료되었거나 연결을 확인할 수 없어 자동 승인을 멈췄습니다. 독립적으로 처리하려면 이 세션의 자동 승인을 다시 켜세요."
            }
            raw.append(session)
            if let owner = owners[value.id], owner != value.id {
                childrenByOwner[owner, default: []].append(session)
            }
        }
        func priority(_ phase: SessionPhase) -> Int {
            switch phase { case .input: return 6; case .approval: return 5; case .working: return 4; case .unknown: return 3; case .idle: return 2; case .ended: return 0 }
        }
        return raw.compactMap { value in
            if let root = owners[value.id], root != value.id { return nil }
            var parent = value
            guard let unsortedChildren = childrenByOwner[value.id], !unsortedChildren.isEmpty else { return parent }
            let children = unsortedChildren.sorted {
                if priority($0.phase) != priority($1.phase) { return priority($0.phase) > priority($1.phase) }
                return $0.id < $1.id
            }
            parent.backgroundSessions = children; parent.ownPhase = value.phase
            parent.detail = "메인과 백그라운드의 질문·알림을 함께 표시합니다. 백그라운드 질문은 연결된 Claude 훅으로 처리합니다."
            if let lead = children.first, value.phase == .unknown || priority(lead.phase) > priority(value.phase) {
                parent.phase = lead.phase; parent.idleSince = lead.idleSince
                parent.backgroundMonitoring = lead.backgroundMonitoring
                parent.activityDetail = lead.activityDetail
            }
            parent.lastActivity = children.reduce(value.lastActivity) { max($0, $1.lastActivity) }
            var notices = value.notices ?? []
            for child in children { notices.append(contentsOf: child.notices ?? []) }
            parent.notices = notices.sorted { $0.date > $1.date }
            if parentSaveFailed {
                parent.detail = "메인·백그라운드 연결을 저장하지 못해 백그라운드 자동 승인을 멈췄습니다. 저장 상태를 확인해주세요."
            }
            return parent
        }
    }

    private func reconcileClaudeActivities(_ registrations: [ClaudeSessionRegistration]) {
        var interactive: [String: String] = [:]
        var activities: [String: ClaudeSessionActivity] = [:]
        for entry in registrations where entry.kind != "bg" {
            if let status = entry.status, ClaudeSessionRegistration.acceptsPrompt(status),
               !(claudeRegistryStatus[entry.processID].map(ClaudeSessionRegistration.acceptsPrompt) ?? false) {
                wakeGroupMailbox(entry.processID)
            }
            interactive[entry.processID] = entry.status
            activities[entry.processID] = entry.activity
            if let activity = entry.activity, activity.status == "waiting", activity.waitingFor == "permission prompt",
               activity != claudeInteractiveActivity[entry.processID], activity.changedAt > (claudeHookObservedAt[entry.processID] ?? .distantPast),
               let session = sessions[entry.processID], session.phase != .approval {
                requestApprovalScreen(session)
            }
        }
        claudeRegistryStatus = interactive
        claudeInteractiveActivity = activities
        var observed = Set<String>()
        for entry in registrations where entry.kind == "bg" {
            let id = entry.processID
            // While a synchronous hook waits here, Claude may still report the previous disk state.
            if liveClaudeHooks.values.contains(where: { $0.request.sessionID == id }) { continue }
            guard var session = sessions[id], session.agent == .claude, session.phase != .ended,
                  let activity = entry.activity else { continue }
            observed.insert(id)
            // A delayed disk update must not reopen a request just answered by a hook.
            guard activity.changedAt > (claudeHookObservedAt[id] ?? .distantPast) else { continue }
            let phase: SessionPhase
            let detail: String
            switch activity.status {
            case "waiting":
                phase = activity.waitingFor == "permission prompt" ? .approval : .input
                // The registry is updated after PreToolUse returns. Keep a current
                // hook's fuller question and identity instead of creating a second
                // notification (or replacing it with incomplete job metadata).
                if session.providerID == activity.providerID, session.pendingInTerminal,
                   session.pendingRequestID?.hasPrefix("hook:") == true,
                   session.phase == phase,
                   activity.questionSummary == nil || activity.questionSummary == session.pendingSummary { continue }
                detail = "이미 열려 있는 요청을 복원했습니다. 이번 요청은 터미널에서 답해주세요. 자동 승인이 켜져 있으면 다음 지원 질문부터 훅으로 응답합니다."
                session.pendingSummary = activity.questionSummary ?? (phase == .approval
                    ? "Claude가 실행 권한 확인을 기다리고 있습니다. 터미널에서 요청 내용을 확인해주세요."
                    : "Claude가 입력을 기다리고 있습니다. 질문 전문은 터미널에서 확인해주세요.")
                session.pendingRequestID = activity.requestID
                session.pendingInTerminal = true
            case "busy":
                phase = .working; detail = "Claude 백그라운드 작업이 진행 중입니다."
                session.pendingSummary = nil; session.pendingRequestID = nil; session.pendingInTerminal = false
            case "idle":
                phase = .idle; detail = "Claude 백그라운드 세션이 다음 지시를 기다리고 있습니다."
                session.pendingSummary = nil; session.pendingRequestID = nil; session.pendingInTerminal = false
            default: continue
            }
            let becameIdle = phase == .idle && session.phase != .idle
            session.providerID = activity.providerID
            session.setPhase(phase, detail: detail, at: activity.changedAt)
            sessions[id] = session
            if becameIdle { wakeGroupMailbox(id) }
            recoveredClaudeStates.insert(id)
        }
        for id in recoveredClaudeStates.subtracting(observed) {
            if sessions[id]?.phase != .ended {
                sessions[id]?.setPhase(.unknown, detail: "Claude의 현재 상태를 다시 확인하고 있습니다.")
                sessions[id]?.pendingSummary = nil; sessions[id]?.pendingRequestID = nil
                sessions[id]?.pendingInTerminal = false
            }
            recoveredClaudeStates.remove(id)
        }
    }

    /// Validate cheap guards first, then compare current scalar fields. Lazy
    /// project reads preserve the phase/rank short circuits of the sort policy.
    private func reusingPresentationOrder(_ rows: [AgentSession], ranks: [String: Int], projects: [String: String],
                                         precedes _: (AgentSession, AgentSession) -> Bool) -> [AgentSession]? {
        guard rows.count > 1 else { return rows }
        let previous = snapshot.sessions
        guard previous.count == rows.count else { return nil }
        var positions: [String: Int] = [:]
        positions.reserveCapacity(rows.count)
        for index in rows.indices {
            guard positions.updateValue(index, forKey: rows[index].id) == nil else { return nil }
        }
        for oldIndex in previous.indices {
            guard let index = positions[previous[oldIndex].id],
                  previous[oldIndex].cwd == rows[index].cwd,
                  (previous[oldIndex].phase == .ended) == (rows[index].phase == .ended) else { return nil }
        }
        var result: [AgentSession] = []
        result.reserveCapacity(rows.count)
        var lastIndex: Int?, lastProject: String?
        var lastID = "", lastEnded = false, lastRank = Int.max
        for oldIndex in previous.indices {
            guard let index = positions.removeValue(forKey: previous[oldIndex].id) else { return nil }
            let id = rows[index].id, ended = rows[index].phase == .ended, rank = ranks[id] ?? Int.max
            var project: String?
            if let leftIndex = lastIndex {
                if lastEnded != ended {
                    guard !lastEnded else { return nil }
                } else if lastRank != rank {
                    guard lastRank < rank else { return nil }
                } else {
                    let leftProject = lastProject ?? projects[lastID] ?? rows[leftIndex].project
                    let rightProject = projects[id] ?? rows[index].project
                    if leftProject != rightProject {
                        guard leftProject.localizedStandardCompare(rightProject) == .orderedAscending else { return nil }
                    } else {
                        guard lastID < id,
                              leftProject.utf8.elementsEqual(rightProject.utf8),
                              leftProject.utf16.elementsEqual(rightProject.utf16) else { return nil }
                    }
                    project = rightProject
                }
            }
            result.append(rows[index])
            lastIndex = index; lastID = id; lastEnded = ended; lastRank = rank; lastProject = project
        }
        guard positions.isEmpty else { return nil }
        return result
    }

    private var claudePromptChannels: [String: String] = [:]
    private var claudePromptAutomatic: [String: Bool] = [:]

    private func syncClaudePromptSuggestions() {
        for (id, channel) in claudePromptChannels {
            let enabled = sessions[id].map { $0.phase != .ended && effectiveAutomatic(id, fallback: $0) } ?? false
            guard claudePromptAutomatic[id] != enabled else { continue }
            do {
                try ClaudePromptBridge.setAutomatic(enabled, path: channel, paths: paths)
                claudePromptAutomatic[id] = enabled
            } catch {
                snapshot.health.auditError = error.localizedDescription
            }
        }
    }

    func publish() {
        if screenPublicationDepth > 0 { screenPublicationPending = true; return }
        projectClaudeApprovals()
        syncClaudePromptSuggestions()
        projectCapacityResumes()
        let duplicatesBySession = duplicateQuestionIDsBySession()
        var confirmations = QuestionConfirmationCache()
        reconcileAutomaticQuestionReplies(duplicatesBySession: duplicatesBySession, confirmations: &confirmations)
        updateQuestionAutomationStates(duplicatesBySession: duplicatesBySession, confirmations: &confirmations)
#if DEBUG
        debugQuestionConfirmationDetections += confirmations.detectionCount
#endif
        updateInboxes()
        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(sessionOrder.count)
        for (rank, id) in sessionOrder.enumerated() { ranks[id] = rank }
        let rows = presentedSessions().map { projectCodexActivity($0) }.map(projectSessionGroup)
        var projects: [String: String] = [:]
        for row in rows where ranks[row.id] == nil { projects[row.id] = row.project }
        let precedes: (AgentSession, AgentSession) -> Bool = {
            if ($0.phase == .ended) != ($1.phase == .ended) { return $0.phase != .ended }
            let left = ranks[$0.id] ?? Int.max, right = ranks[$1.id] ?? Int.max
            if left != right { return left < right }
            let leftProject = projects[$0.id] ?? $0.project, rightProject = projects[$1.id] ?? $1.project
            if leftProject != rightProject { return leftProject.localizedStandardCompare(rightProject) == .orderedAscending }
            return $0.id < $1.id
        }
        let presented = reusingPresentationOrder(rows, ranks: ranks, projects: projects, precedes: precedes)
            ?? rows.sorted(by: precedes)
        // Heartbeats still reconcile timers and notices, but identical state must
        // not invalidate every SwiftUI window and notification subscription.
        if snapshot.sessions != presented { snapshot.sessions = presented }
    }

    /// A single host result is synchronous: publish all of its sessions together, without
    /// holding a batch across an await or delaying independent hooks and user actions.
    func withScreenPublicationBatch(_ body: () -> Void) {
        screenPublicationDepth += 1
        defer {
            screenPublicationDepth -= 1
            if screenPublicationDepth == 0, screenPublicationPending {
                screenPublicationPending = false
                publish()
            }
        }
        body()
    }

    /// Reorder only the visible slots; filtered-out sessions keep their positions.
    /// IDs bind a native List move to the exact rows shown when it was requested.
    public func moveSessions(fromOffsets offsets: IndexSet, toOffset destination: Int, visibleIDs: [String]) throws {
        guard !offsets.isEmpty else { return }
        let current = snapshot.sessions.filter { $0.phase != .ended }.map(\.id)
        let visible = Set(visibleIDs)
        guard visible.count == visibleIDs.count,
              current.filter({ visible.contains($0) }) == visibleIDs,
              (0...visibleIDs.count).contains(destination),
              offsets.allSatisfy({ visibleIDs.indices.contains($0) }) else {
            throw AppError.message("터미널 목록이 변경되었습니다. 현재 목록에서 다시 이동해주세요.")
        }
        let moved = offsets.map { visibleIDs[$0] }
        var reordered = visibleIDs.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        reordered.insert(contentsOf: moved, at: destination - offsets.filter { $0 < destination }.count)
        guard reordered != visibleIDs else { return }
        var iterator = reordered.makeIterator()
        let next = current.map { visible.contains($0) ? iterator.next()! : $0 }
        let json = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        // Commit the preference before publishing so a failed save cannot look successful.
        try store.set("sessionOrder", json)
        sessionOrder = next
        publish()
    }

    public func setCustomization(_ id: String, value: SessionCustomization) throws {
        guard var session = sessions[id], session.phase != .ended else {
            throw AppError.message("이 세션이 종료되어 표시 설정을 저장할 수 없습니다. 현재 목록에서 세션을 다시 선택해주세요.")
        }
        let value = try value.normalized()
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        try store.set("customization:\(id)", json)
        session.customization = value.isEmpty ? nil : value
        sessions[id] = session
        publish()
    }

    public func markNotificationsRead(_ id: String, interruptionID: String? = nil) throws {
        if let interruptionID, sessions[id]?.interruption?.id != interruptionID {
            throw RemoteHTTPError(409, "오류가 바뀌었습니다. 현재 오류 내용을 확인해주세요.")
        }
        var updated: [String: SessionInbox] = [:], values: [String: String] = [:]
        var interruptions: [String: SessionInterruption] = [:]
        for member in groupIDs(id) {
            if var inbox = inboxes[member], inbox.markRead() {
                values["inbox:\(member)"] = String(decoding: try JSONEncoder().encode(inbox), as: UTF8.self)
                updated[member] = inbox
            }
            if var error = sessions[member]?.interruption, error.acknowledgedAt == nil {
                error.acknowledgedAt = Date()
                values["interruption:\(member)"] = String(decoding: try JSONEncoder().encode(error), as: UTF8.self)
                interruptions[member] = error
            }
        }
        guard !values.isEmpty else { return }
        try store.setValues(values)
        for (member, inbox) in updated {
            inboxes[member] = inbox
            sessions[member]?.notices = inbox.entries.isEmpty ? nil : inbox.entries
        }
        for (member, error) in interruptions { sessions[member]?.interruption = error }
        publish()
    }

    public func isNotificationRead(sessionID: String, sourceKey: String) -> Bool {
        inboxes[sessionID]?.isRead(sourceKey) ?? false
    }

    /// Refresh delayed badges without process discovery; used by native previews as well.
    public func refreshNotices() { publish() }

    public func setQuestionNotificationDelay(_ seconds: Int) throws {
        guard EngineSnapshot.questionNotificationDelayRange.contains(seconds) else {
            throw AppError.message("질문 알림 대기 시간은 1~3600초로 입력해주세요.")
        }
        try store.set("questionNotificationDelaySeconds", String(seconds))
        snapshot.questionNotificationDelaySeconds = seconds
    }

    func restorePreferences(_ session: inout AgentSession) {
        session.automatic = store.value("automatic:\(session.id)") == "true"
        if let saved=store.value("codexApprovalBinding:"+session.id) { session.codexApprovalBinding=try? JSONDecoder().decode(CodexApprovalBinding.self,from:Data(saved.utf8)) }
        if let text=store.value("osPermissionPolicy:"+session.id),let data=text.data(using:.utf8),
           let saved=try? JSONDecoder().decode(OSPermissionPolicyEnvelope.self,from:data),saved.source==osPermissionSource(session) {
            session.osPermissionPolicy=saved.policy
            osPermissionPolicySources[session.id]=saved.source
        }
        session.customization = nil
        if let saved = store.value("customization:\(session.id)"),
           let decoded = try? JSONDecoder().decode(SessionCustomization.self, from: Data(saved.utf8)),
           let value = try? decoded.normalized(), !value.isEmpty {
            session.customization = value
        }
        session.notices = nil
        if let saved = store.value("interruption:\(session.id)") {
            session.interruption = try? JSONDecoder().decode(SessionInterruption.self, from:Data(saved.utf8))
        }
        restoreNotificationReceipts(&session)
        lastScreenGuard[session.id] = store.value("screenGuardAudit:" + session.id)
        if let state = restoredSystemSafety(session.id) {
            systemSafetyStates[session.id] = state
            session.systemSafety = state.notice
        }
    }

    private func restoredSystemSafety(_ id: String) -> SystemSafetyState? {
        let key = "systemSafety:" + id
        guard let saved = store.value(key) else { return nil }
        let data = Data(saved.utf8)
        if let state = try? JSONDecoder().decode(SystemSafetyState.self, from: data) {
            return state.notice.risk.blocksAutomatically ? state : nil
        }
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject,
           let notice = object["notice"] as? JSONObject, let risk = notice["risk"] as? JSONObject, risk["rule"] == nil {
            try? store.discardSetting(key, matching: saved)
        }
        return nil
    }

    private func restoreNotificationReceipts(_ session: inout AgentSession) {
        if let saved = store.value("inbox:\(session.id)"),
           let inbox = try? JSONDecoder().decode(SessionInbox.self, from: Data(saved.utf8)) {
            inboxes[session.id] = inbox
            session.notices = inbox.entries.isEmpty ? nil : inbox.entries
        }
        guard let error = session.interruption else { return }
        if let saved = store.value("interruption:\(session.id)"),
           let current = try? JSONDecoder().decode(SessionInterruption.self, from: Data(saved.utf8)), current.id == error.id {
            session.interruption?.acknowledgedAt = current.acknowledgedAt
        }
        // Older versions stored only the exact inbox receipt; a later error has
        // a different key and must remain unread. Recovery state stays intact.
        if session.interruption?.acknowledgedAt == nil,
           inboxes[session.id]?.isRead(SessionNotice.key(.question, "interruption:" + error.id)) == true {
            session.interruption?.acknowledgedAt = Date()
        }
    }

    private func updateInboxes() {
        noticeKeyCache?.beginPass()
        defer { if noticeKeyCache?.finishPass() == false { noticeKeyCache = nil } }
        var saveError: String?
        let now = Date()
        for id in Array(sessions.keys) {
            guard var session = sessions[id] else { continue }
            let recentCompletion = session.phase != .ended && session.completion.map { now.timeIntervalSince($0.date) <= 300 } == true
            let hasAttentionInputs = session.systemSafety != nil || session.interruption != nil ||
                session.queuedQuestions?.contains(where: \.needsAnswer) == true ||
                session.claudeApprovals?.isEmpty == false || session.pendingSummary != nil || !session.backgroundChildren.isEmpty
            if (session.agent == .shell || !hasAttentionInputs) && !recentCompletion && inboxes[id] == nil { continue }
            var inbox = inboxes[id] ?? SessionInbox()
            let observed = session.phase == .ended || (session.phase != .unknown &&
                (session.agent != .codex || (session.codexQuestionsObservedAt != nil && session.codexQuestionsError == nil)))
            var update = SessionInbox.Update(moving: &inbox, at: now, reconcilesAbsence: observed)
            if session.agent != .shell && hasAttentionInputs {
                session.automatic = effectiveAutomatic(id)
                AttentionRequest.collectInbox(session, paused: snapshot.paused, into: &update, keyCache: &noticeKeyCache)
            }
            if recentCompletion, let completion = session.completion {
                if noticeKeyCache == nil { noticeKeyCache = SessionNotice.KeyCache() }
                update.append(key: noticeKeyCache!.key(.completion, completion.id), kind: .completion, summary: completion.summary)
            }
            if update.count == 0 && inboxes[id] == nil { continue }
            guard update.finish(into: &inbox) else { continue }
            do {
                try store.set("inbox:\(id)", String(decoding: try JSONEncoder().encode(inbox), as: UTF8.self))
                inboxes[id] = inbox
                sessions[id]?.notices = inbox.entries.isEmpty ? nil : inbox.entries
            } catch { saveError = "알림 배지를 저장하지 못했습니다. \(error.localizedDescription)" }
        }
        if snapshot.health.noticeError != saveError { snapshot.health.noticeError = saveError }
    }

    public func refresh() async {
        let epoch = observationEpoch
        await refreshDiscovery()
        guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch else { return }
        async let questions = refreshCodexHistory()
        await refreshScreens()
        _ = await questions
        publish()
    }

    public func refresh(sessionIDs: Set<String>) async {
        let selected = sessionIDs.compactMap { sessions[$0] }.filter { $0.phase != .ended }
        guard !selected.isEmpty else { return }
        async let questions = refreshCodexHistory(sessionIDs: sessionIDs)
        await withTaskGroup(of: Void.self) { reads in
            for (host, targets) in Dictionary(grouping: selected, by: { ScreenHost(kind: $0.terminal) }) {
                guard let host else { continue }
                reads.addTask { @MainActor in
                    await self.refreshScreenHost(host, reportConnecting: false, targets: targets,
                                                 hostTargets: self.pollingTargets(host), selectedOnly: true)
                }
            }
        }
        _ = await questions
        publish()
    }

    private func invalidateObservationTasks() {
        observationEpoch &+= 1
        metadataObservations.invalidate()
        terminalDirectoryTask?.cancel(); terminalDirectoryTask = nil
        nextTerminalDirectoryRead = 0
        for task in conversationListReads.values { task.cancel() }
        conversationListReads.removeAll()
        for entry in textObservationFlights.values { entry.flight.read.cancel() }
        textObservationFlights.removeAll()
        textObservationFrames.removeAll()
        discoveryTask?.cancel(); discoveryTask = nil
        groupIdentityObservationTask?.cancel(); groupIdentityObservationTask = nil
        for read in hostScreenReads.values { read.task.cancel() }
        hostScreenReads.removeAll()
    }

    func refreshDiscovery() async {
        guard !Task.isCancelled, !remoteInputStopped else { return }
        if let discoveryTask { return await discoveryTask.value }
        let epoch = observationEpoch
        let task = Task {
            await performDiscovery(epoch: epoch)
            if observationEpoch == epoch {
                discoveryTask = nil
                if !initialDiscoveryComplete { initialDiscoveryComplete = true }
            }
        }
        discoveryTask = task
        await task.value
    }

    private func performDiscovery(epoch: UInt64) async {
        var publishedDiscovery = false
        let began = Date()
        let discoveryCapturedUptime = ProcessInfo.processInfo.systemUptime
        let discoverySnapshotToken = UUID()
        activeDiscoverySnapshotUptimes[discoverySnapshotToken] = discoveryCapturedUptime
        defer { activeDiscoverySnapshotUptimes.removeValue(forKey: discoverySnapshotToken) }
        let initialLive = retainedDiscoverySessionIDs ?? []
        do {
            let reader = discoveryReader, registry = claudeRegistryReader
            let (discovered, found) = try await Task.detached(priority: .utility) {
                let records = try reader()
                return (records, ProcessDiscovery.sessions(records))
            }.value
            guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch else { return }
            let agyRevisions = agyEvents.mapValues(\.revision)
            async let registrations = Task.detached(priority: .utility) { registry(discovered) }.value
            async let agyRead = Task.detached(priority: .utility) {
                var ids: [String: String] = [:]
                for record in discovered where record.agent == .agy {
                    ids[record.key] = ProcessOpenFiles.agyConversation(pid: record.pid, started: record.started)
                }
                return ids
            }.value
            let identities = found.map(\.id)
            let dueIDs = Set(ProcessDiscovery.workingDirectoryRefreshIDs(identities,
                lastRead: workingDirectoryReadAt, now: ProcessInfo.processInfo.systemUptime))
            let directoryTargets = found.filter { dueIDs.contains($0.id) }
            let directories: [String: String]
            if directoryTargets.isEmpty { directories = [:] }
            else {
                directories = await Task.detached(priority: .utility) {
                    let paths = ProcessDiscovery.workingDirectories(pids: directoryTargets.map(\.pid))
                    return Dictionary(directoryTargets.compactMap { session in paths[session.pid].map { (session.id, $0) } }, uniquingKeysWith: { a, _ in a })
                }.value
            }
            let (agyIDs, claudeRegistrations) = await (agyRead, registrations)
            guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch else { return }
            let readAt = ProcessInfo.processInfo.systemUptime
            let liveIDs = Set(identities)
            workingDirectoryReadAt = workingDirectoryReadAt.filter { liveIDs.contains($0.key) }
            workingDirectoriesBySession = workingDirectoriesBySession.filter { liveIDs.contains($0.key) }
            for session in directoryTargets { workingDirectoryReadAt[session.id] = readAt }
            workingDirectoriesBySession.merge(directories) { _, latest in latest }
            if snapshot.health.discoveryError != nil { snapshot.health.discoveryError = nil }
            for record in discovered where record.agent == .agy && agyRevisions[record.key] == agyEvents[record.key]?.revision {
                let prevConvUptime = max(agyConversationObservedUptime[record.key] ?? 0, agyKnownProcessRecords[record.key]?.observedUptime ?? 0)
                if discoveryCapturedUptime >= prevConvUptime,
                   let id = agyIDs[record.key], !id.isEmpty,
                   let event = agyEvents[record.key],
                   event.observedUptime <= discoveryCapturedUptime,
                   event.conversationId.lowercased() != id.lowercased() {
                    pruneAgyCleanSessions(forSessionID: record.key, preservingConversationID: id)
                    revokeAgyLease(record.key)
                    agyEvents.removeValue(forKey: record.key)
                    sessions[record.key]?.setPhase(.unknown, detail: "agy 대화 상태를 확인하고 있습니다.")
                    sessions[record.key]?.channel = ApprovalChannel.none
                }
            }
            // Hooks can discover a process after this snapshot was taken. Keep its
            // freshly verified identity and ancestry until the next observation.
            let recent = sessions.values.filter {
                $0.agent == .claude && $0.phase != .ended && !liveIDs.contains($0.id)
                    && ((!initialLive.contains($0.id) && retainedDiscoverySessionIDs?.contains($0.id) == true)
                        || ($0.channel == .hook && $0.lastActivity >= began))
            }
            var current = found, currentRecords = discovered, currentRegistrations = claudeRegistrations
            if !recent.isEmpty {
                let known = ProcessDiscovery.index(records)
                let fresh = ProcessDiscovery.index(recent.flatMap { ProcessDiscovery.ancestors(of: $0.pid, byPID: known) })
                let pids = Set(recent.map(\.pid))
                current.removeAll { pids.contains($0.pid) }
                current.append(contentsOf: recent)
                currentRecords.removeAll { fresh[$0.pid] != nil }
                currentRecords.append(contentsOf: fresh.values)
                let keys = Set(recent.map(\.id))
                currentRegistrations += claudeRegistryReader(fresh.values.filter { keys.contains($0.key) }).filter { keys.contains($0.processID) }
            }
            updateDiscovery(current, records: currentRecords, directories: workingDirectoriesBySession, claudeRegistrations: currentRegistrations, agyIDs: agyIDs, capturedUptime: discoveryCapturedUptime)
            publishedDiscovery = true
        } catch {
            guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch else { return }
            if snapshot.health.discoveryError != error.localizedDescription { snapshot.health.discoveryError = error.localizedDescription }
        }
        refreshGitBranches()
        if !publishedDiscovery { publish() }
    }

    // The CLI may keep its launch directory even after the thread moves.
    // Use the thread's directory only for a matching, still-active binding.
    func codexHistorySession(_ session: AgentSession) -> AgentSession? {
        guard let binding = session.codexApprovalBinding else { return session }
        guard currentApprovalRoot(session) else { return nil }
        guard let directory = codexDirectories[session.id], !directory.retired,
              directory.tty == session.tty, directory.terminal == session.terminal,
              UUID(uuidString: binding.threadID) == directory.id else { return session }
        var source = session
        source.cwd = directory.cwd
        return source
    }

    private func refreshCodexHistory(sessionIDs: Set<String>? = nil) async -> (targetCount: Int, responsive: Bool)? {
        let epoch = observationEpoch
        let automationEpochs = automationRuntime.epochs
        let automationDefaultEpoch = automationRuntime.defaultEpoch
        let codexTargets = sessions.values.filter { $0.agent == .codex && $0.phase != .ended && (sessionIDs?.contains($0.id) ?? true) }
        if sessionIDs != nil && codexTargets.isEmpty { return (0, false) }
        let inputs = codexTargets.compactMap { codexHistorySession($0) }
        let reading = Dictionary(uniqueKeysWithValues: inputs.map { ($0.id, $0.cwd) })
        var updates = await codexQuestions.collect(inputs, partial: sessionIDs != nil)
        guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch else { return nil }
        for session in codexTargets where reading[session.id] == nil {
            let message: String
            if codexDirectories[session.id]?.retired == true {
                message = "초기화 후 새 대화 ID를 확인하고 있습니다. 이전 대화의 승인은 보류합니다."
            } else if !session.automatic && projectCodexActivity(session).canReconnectCodexApprovals {
                message = "이전 대화의 연결이 남아 있습니다. 자동 승인을 켜면 현재 탭의 대화를 다시 확인합니다."
            } else {
                message = "대화 연결 확인에서 현재 대화를 확인해주세요."
            }
            updates.append(.init(sessionID: session.id, questions: nil, error: message))
        }
        let originals = Dictionary(uniqueKeysWithValues: codexTargets.map { ($0.id, $0) })
        updateCodexQuestions(updates.filter { update in
            let id = update.sessionID
            guard let original = originals[id], let current = sessions[id], current.phase != .ended else { return false }
            return (automationEpochs[id] ?? automationDefaultEpoch) == automationRuntime.epoch(id)
                && original.pid == current.pid && original.started == current.started && original.tty == current.tty
                && original.cwd == current.cwd && original.codexApprovalBinding?.threadID == current.codexApprovalBinding?.threadID
                && reading[id] == codexHistorySession(current)?.cwd
        })
        let responsive = codexTargets.contains { target in
            guard let current = sessions[target.id] else { return false }
            return current.unansweredQuestions.contains(where: { $0.hasLaterUserMessage != true }) ||
                capacityStates[target.id].map { $0.phase == .waiting && $0.deadline.timeIntervalSinceNow <= 2 } == true
        }
        return (codexTargets.count, responsive)
    }

    private func reserveQuestionSettingsCacheEntry(_ id: String) {
        if persistedQuestionSettings[id] == nil, persistedQuestionSettings.count >= Self.persistedQuestionSettingsLimit {
            persistedQuestionSettings.removeAll(keepingCapacity: true)
        }
    }

    private func persistedQuestionIsDismissed(_ id: String) -> Bool {
        reserveQuestionSettingsCacheEntry(id)
        var settings = persistedQuestionSettings[id] ?? PersistedQuestionSettings()
        if !settings.dismissalLoaded {
            settings.dismissed = store.value("dismissedQuestion:\(id)") == "true"
            settings.dismissalLoaded = true
            persistedQuestionSettings[id] = settings
        }
        return settings.dismissed
    }

    private func persistedQuestionAutomation(_ id: String) -> QuestionAutomation.Phase? {
        reserveQuestionSettingsCacheEntry(id)
        var settings = persistedQuestionSettings[id] ?? PersistedQuestionSettings()
        if !settings.automationLoaded {
            if let saved = store.value("questionAutomation:\(id)"),
               let phase = QuestionAutomation.Phase(rawValue: saved), [.editing, .cancelled].contains(phase) {
                settings.automation = phase
            }
            settings.automationLoaded = true
            persistedQuestionSettings[id] = settings
        }
        return settings.automation
    }

    private func pollingTargets(_ host: ScreenHost) -> [AgentSession] {
        sessions.values.filter { $0.agent != .shell && $0.terminal == host.kind && $0.phase != .ended }
    }

    func requestApprovalScreen(_ session: AgentSession) {
        guard !remoteInputStopped, session.phase != .ended, let host = ScreenHost(kind: session.terminal),
              !registeredBackgroundClaude.contains(session.id), claudeParents[session.id] == nil,
              !hasBackgroundChildren(session.id),
              !liveClaudeHooks.values.contains(where: { $0.request.sessionID == session.id }) else { return }
        if host == .terminal, session.agent == .claude, screenConnections[host]?.enabled == true {
            approvalScreenRequestedAt[session.id] = Date()
        }
        requestScreenRefresh(host, ids: [session.id])
    }

    func requestScreenRefresh(_ host: ScreenHost, ids: Set<String>? = nil) {
        guard screenConnections[host]?.enabled == true else { return }
        let targets = ids ?? Set(pollingTargets(host).map(\.id))
        requestedScreenRefresh[host, default: []].formUnion(targets)
        screenPollSignals[host]?.notify()
    }

    private struct ScreenPollingIdentity: Hashable {
        let sessionID: String
        let tty: String
        let screenHandle: String?
    }
    private func pollingIdentities() -> [ScreenHost: Set<ScreenPollingIdentity>] {
        var result = Dictionary(uniqueKeysWithValues: ScreenHost.allCases.map { ($0, Set<ScreenPollingIdentity>()) })
        for session in sessions.values where session.agent != .shell && session.phase != .ended {
            guard let host = ScreenHost(kind: session.terminal) else { continue }
            result[host, default: []].insert(ScreenPollingIdentity(sessionID: session.id, tty: session.tty, screenHandle: session.screenHandle))
        }
        return result
    }

    /// Monitor cadence of each session, from that session's own state. A host
    /// pass reads only the sessions whose cadence is due, so an approval or
    /// question screen in one tab keeps its 0.5-second cadence while idle tabs
    /// stay at three seconds.
    private func screenReadPlan(_ host: ScreenHost, targets: [AgentSession]) -> (intervals: [String: TimeInterval], approvals: Set<String>) {
        guard !targets.isEmpty, screenConnections[host]?.enabled == true,
              screenConnections[host]?.permissionBlocked != true else {
            return (Dictionary(targets.map { ($0.id, 8) }, uniquingKeysWith: min), [])
        }
        let now = Date()
        // The slow part of automaticInputBusy is scanning pendingActions for a
        // matching session. Index those few actions once instead of doing that
        // search once per terminal target.
        let pendingActionSessions = Set(pendingActions.values.lazy.map(\.sessionID))
        var result: [String: TimeInterval] = [:]
        var approvals = Set<String>()
        result.reserveCapacity(targets.count)
        for target in targets {
            let id = target.id
            let hasPriorityInput = remoteInputSessions.contains(id) || remoteInputUntil[id].map { now < $0 } == true
            let hasAutomaticInput = automaticInputSessions.contains(id) || systemSafetyTasks[id] != nil ||
                capacityStates[id]?.phase == .sending || pendingActionSessions.contains(id)
            // An unsent composer draft is .input without any pending request
            // or question. Nothing can be approved until the user sends it, so
            // it reads every 2 s; phone input keeps the 0.35-second cadence.
            let draftOnly = target.phase == .input && !target.pendingInTerminal && target.pendingRequestID == nil &&
                target.pendingSummary == nil && !target.questions.contains { $0.needsAnswer || $0.reply?.phase == .sending }
            let automatic = !snapshot.paused && effectiveAutomatic(id)
            let waiting = host == .terminal && screens[id]?.attempted != true && screens[id]?.scheduledID == nil &&
                RemoteTerminalPolling.prioritizeApproval(target, automatic: automatic, now: now,
                    requestedAt: approvalScreenRequestedAt[id], observedAt: screenObservedAt[id], conversation: groupConversationStarts[id],
                    pendingSignal: codexStatusObserver.reads.requiredAfter(id) != nil)
            if waiting { approvals.insert(id) }
            let interval = RemoteTerminalPolling.sessionInterval(
                priorityInput: hasPriorityInput || hasAutomaticInput,
                automatic: automatic,
                awaitingAnswer: waiting || target.phase == .approval || (target.phase == .input && !draftOnly) ||
                    capacityStates[id].map({ $0.phase == .waiting && $0.deadline.timeIntervalSince(now) <= 2 }) == true,
                composerDraft: draftOnly,
                interrupted: target.interruption?.needsAttention == true,
                active: target.phase == .working || target.phase == .unknown,
                unchangedReads: unchangedSessionReads[id] ?? 0)
            // A newly discovered tab needs a second observation to confirm its idle composer.
            let initialRead = target.phase == .unknown && now.timeIntervalSince(target.lastActivity) < 8 && (unchangedSessionReads[id] ?? 0) < 2
            // The server can signal before the TUI paints. Recheck just this
            // tab briefly, without re-sending an input or accelerating idle tabs.
            let awaitingPaint = waiting && target.agent == .codex && target.phase != .approval &&
                approvalScreenRequestedAt[id].map { (0..<1).contains(now.timeIntervalSince($0)) } == true
            let cadence = awaitingPaint ? min(interval, 0.15) : initialRead ? min(interval, 1) : interval
            result[id] = min(result[id] ?? cadence, cadence)
        }
        return (result, approvals)
    }

    private func updateSessionMonitoringActivity() {
        reconcileCodexStatusObserver()
        let needed = pollTask != nil && sessions.values.contains { session in
            guard session.phase != .ended, session.agent != .shell,
                  session.terminal == .terminal || session.terminal == .iterm,
                  let host = ScreenHost(kind: session.terminal) else { return false }
            return screenConnections[host]?.enabled == true
        }
        monitoring.set(.screen, active: needed)
    }

    /// Screen polling never awaits optional metadata. The stable tab inventory
    /// covers inactive tabs as well, without asking Terminal to switch selection.
    func requestTerminalDirectory(_ targets: [AgentSession]) {
        guard terminalDirectoryTask == nil, ProcessInfo.processInfo.systemUptime >= nextTerminalDirectoryRead,
              let read = screenAdapters[.terminal]?.monitorDirectory,
              let connection = screenConnections[.terminal], connection.enabled, !connection.permissionBlocked else { return }
        let epoch = observationEpoch
        let unique = Dictionary(grouping: targets, by: \.tty).compactMapValues { $0.count == 1 ? $0.first : nil }
        let work = Task.detached(priority: .utility) { try? read() }
        terminalDirectoryTask = Task { [weak self] in
            let directory = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, self.observationEpoch == epoch else { return }
            self.terminalDirectoryTask = nil
            guard !Task.isCancelled, !self.remoteInputStopped, let live = self.screenConnections[.terminal],
                  live.enabled, !live.permissionBlocked, live.connectID == connection.connectID else { return }
            self.nextTerminalDirectoryRead = ProcessInfo.processInfo.systemUptime + (directory == nil ? 2 : 8)
            guard let directory else { return }
            let owners = Dictionary(grouping: self.pollingTargets(.terminal), by: \.tty)
            var changed = false
            for (tty, original) in unique {
                guard let title = directory.titles[tty], title != original.terminalTitle,
                      let matches = owners[tty], matches.count == 1, let current = matches.first,
                      current.id == original.id, current.pid == original.pid, current.started == original.started,
                      current.terminalTitle == original.terminalTitle else { continue }
                self.sessions[current.id]?.terminalTitle = title
                changed = true
            }
            if changed { self.publish() }
        }
    }

    private func startObservationPolling() {
        guard pollTask != nil, !remoteInputStopped, !Task.isCancelled else { return }
        if historyPollTask == nil {
            let observation = historyPollSignal.observe()
            historyPollTask = Task { [weak self] in
                await observation.waitForChange(timeout: 0)
                while !Task.isCancelled, let self, !self.remoteInputStopped {
                    let started = ProcessInfo.processInfo.systemUptime
                    let state = await self.refreshCodexHistory()
                    if let state, state.targetCount == 0 {
                        await observation.waitForChange()
                        continue
                    }
                    let interval: TimeInterval
                    if state?.responsive == true && !self.snapshot.paused { interval = 1 }
                    else { interval = 2 }
                    await observation.waitForChange(timeout: max(0.1, interval - (ProcessInfo.processInfo.systemUptime - started)))
                }
            }
        }
        for host in ScreenHost.allCases where screenPollTasks[host] == nil {
            guard let observation = screenPollSignals[host]?.observe() else { continue }
            screenPollTasks[host] = Task(priority: .userInitiated) { [weak self] in
                await observation.waitForChange(timeout: 0)
                var refreshAll = true
                var refreshPending = Set<String>()
                var rotation = RemoteTerminalPolling.MonitorRotation()
                while !Task.isCancelled, let self, !self.remoteInputStopped {
                    guard self.screenConnections[host]?.enabled == true else {
                        await observation.waitForChange()
                        continue
                    }
                    if self.screenAdapters[host]?.usesHostIPC == true {
                        let cooldown = AutomationIPC.shared.cooldownRemaining(host.title)
                        if cooldown > 0 {
                            await observation.waitForChange(timeout: cooldown)
                            continue
                        }
                    }
                    if let retryAfter = self.screenConnections[host]?.retryAfter,
                       retryAfter > Date() {
                        await observation.waitForChange(timeout: min(8,retryAfter.timeIntervalSinceNow))
                        continue
                    }
                    if self.screenConnections[host]?.permissionBlocked == true {
                        guard self.screenAdapters[host]?.usesHostIPC == true else {
                            await observation.waitForChange()
                            continue
                        }
                        let connectionID = self.screenConnections[host]?.connectID
                        let granted = try? await HostAutomationPermission.check(host)
                        guard !Task.isCancelled, self.screenConnections[host]?.enabled == true,
                              self.screenConnections[host]?.connectID == connectionID else { continue }
                        guard granted == true else {
                            self.screenConnections[host]?.retryAfter = Date().addingTimeInterval(15)
                            continue
                        }
                        self.screenConnections[host]?.permissionBlocked = false
                        refreshAll = true
                    }
                    let targets = self.pollingTargets(host)
                    guard !targets.isEmpty else {
                        refreshPending.removeAll()
                        rotation = .init()
                        self.requestedScreenRefresh.removeValue(forKey: host)
                        await observation.waitForChange()
                        continue
                    }
                    let ids = targets.map(\.id)
                    let requested = self.requestedScreenRefresh.removeValue(forKey: host) ?? []
                    let added = refreshAll ? Set(ids) : requested.intersection(ids)
                    refreshAll = false
                    refreshPending.formUnion(added)
                    refreshPending.formIntersection(ids)
                    for id in added { self.unchangedSessionReads[id] = 0 }
                    let started = ProcessInfo.processInfo.systemUptime
                    let (intervals, approvals) = self.screenReadPlan(host, targets: targets)
                    let due = rotation.next(ids, pending: refreshPending, approvals: approvals, intervals: intervals,
                        lastRead: self.screenReadAt, now: started, limit: self.screenAdapters[host]?.usesHostIPC == true ? (self.screenConnections[host]?.batchSize.limit ?? 2) : ids.count)
                    if !due.isEmpty {
                        let byID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
                        let progress = MonitorReadProgress(responsive: host == .terminal &&
                            (!approvals.isDisjoint(with: due) || (self.screenConnections[host]?.admissionMisses ?? 0) >= 2))
                        let read = await self.refreshScreenHost(host, reportConnecting:false,
                            targets: due.compactMap { byID[$0] }, hostTargets: targets, monitoring: true, progress: progress)
                        if read != nil {
                            refreshPending.subtract(due)
                            refreshPending.formUnion(progress.deferredIDs)
                        }
                        let finished = ProcessInfo.processInfo.systemUptime
                        if host == .terminal, read != nil {
                            // Host admission, unrelated work and parsing are not
                            // evidence that the individual Terminal tab is slow.
                            let timing = progress.timing(byID[due[0]]?.tty ?? "")
                            let end = timing.received ?? finished
                            rotation.completed(due, started: timing.admitted ?? end, finished: end, deferred: progress.deferredIDs)
                        }
                        for id in due where (self.screenReadAt[id] ?? 0) >= started && finished - started >= (intervals[id] ?? 0) {
                            self.screenReadAt[id] = finished
                        }
                    }
                    let currentTargets = due.isEmpty ? targets : self.pollingTargets(host)
                    // Don't add optional Apple events to a stalled Terminal.
                    // Resume enumeration as soon as one monitor read succeeds.
                    if host == .terminal, !currentTargets.isEmpty,
                       currentTargets.contains(where: { (self.lastConfirmedScreenRead[$0.id] ?? -.infinity) >= started }) {
                        self.requestTerminalDirectory(currentTargets)
                    }
                    let nextIntervals = due.isEmpty ? intervals : self.screenReadPlan(host, targets: currentTargets).intervals
                    let delay = RemoteTerminalPolling.nextReadDelay(currentTargets.map(\.id),
                        intervals: nextIntervals, lastRead: self.screenReadAt,
                        now: ProcessInfo.processInfo.systemUptime)
                    await observation.waitForChange(timeout: refreshPending.isEmpty ? delay : min(0.1, delay))
                }
            }
        }
    }

    private func refreshGitBranches() {
        guard gitBranchTask == nil else { return }
        let branchTargets = sessions.values.filter { $0.agent != .shell && $0.phase != .ended && !$0.cwd.isEmpty }
        let directories = Dictionary(branchTargets.map { ($0.id, $0.cwd) }, uniquingKeysWith: { _, latest in latest })
        guard !directories.isEmpty else { gitBranchTargets = [:]; return }
        let now = ProcessInfo.processInfo.systemUptime
        guard directories != gitBranchTargets || now - gitBranchRefreshUptime >= 15 else { return }
        gitBranchTargets = directories
        gitBranchRefreshUptime = now
        gitBranchTask = Task { [weak self] in
            let updates = await GitBranchReader.collect(branchTargets)
            guard !Task.isCancelled, let self else { return }
            self.updateGitBranches(updates)
            self.gitBranchTask = nil
        }
    }

    public func updateGitBranches(_ updates: [GitBranchUpdate]) {
        var changed = false
        for update in updates {
            guard let session = sessions[update.sessionID], session.agent != .shell,
                  session.phase != .ended, session.cwd == update.cwd,
                  session.gitBranch != update.state else { continue }
            sessions[session.id]?.gitBranch = update.state
            changed = true
        }
        if changed { publish() }
    }

    public func updateCodexQuestions(_ updates: [CodexQuestionUpdate], at date: Date = Date()) {
        var needsPublish = false
        for update in updates {
            guard var session = sessions[update.sessionID], session.agent == .codex, session.phase != .ended else { continue }
            if let token=update.progressToken,update.error==nil {codexProgressHistory[session.id]=(token,date)}
            else {codexProgressHistory.removeValue(forKey:session.id)}
            let wasReadable = readableQuestionSessions.contains(session.id)
            let previousQuestions = session.queuedQuestions, previousError = session.codexQuestionsError
            let previousCompletion = session.completion, previousCompletionError = session.completionError
            let previousObservedAt = session.codexQuestionsObservedAt
            var questionsChanged = false
            session.codexQuestionsError = update.error
            session.completionError = update.completionError ?? (update.turn == nil && !update.completionReadPending ? update.error : nil)
            if let turn = update.turn {
                let previousTurn = codexTurns.updateValue((turn, date), forKey: session.id)?.0
                let completed = codexCompletions.observe(turn, sessionID: session.id, at: date)
                if turn.status != "completed" || session.completion?.id != "codex:\(turn.threadID):\(turn.turnID ?? "")" {
                    session.completion = nil
                }
                if turn.status == "completed", previousTurn != turn, let prompt = turn.userPrompt, let turnID = turn.turnID {
                    receiveGroupTurn(conversation: turn.threadID, turn: "codex:" + turnID, prompt: prompt, response: turn.summary)
                }
                if let completed {
                    session.completion = completed
                    if turn.userPrompt.flatMap(SessionGroupMessage.terminalMessageID) == nil {
                        noteGroupCompletion(session.id, completed, conversation: turn.threadID,
                                            prompt: turn.userPrompt, turn: turn.turnID.map { "codex:" + $0 })
                    }
                }
            } else if update.completionReadPending || update.error != nil || update.completionError != nil {
                codexTurns.removeValue(forKey: session.id)
                session.completion = nil
            }
            if update.error == nil, let questions = update.questions {
                let threadID = update.threadID ?? update.turn?.threadID ?? questions.first?.threadID
                    ?? questionThreadBySession[session.id] ?? session.id
                let threadChanged = questionThreadBySession[session.id] != threadID
                if threadChanged {
                    restoredQuestionIDs.formUnion(questions.map(\.id))
                    questionThreadBySession[session.id] = threadID
                    clearFencedCodexVerification(session.id)
                    needsPublish = true
                }
                var previousByID: [String: QueuedQuestion] = [:]
                if let previousQuestions {
                    previousByID.reserveCapacity(previousQuestions.count)
                    for previous in previousQuestions where previousByID[previous.id] == nil {
                        previousByID[previous.id] = previous
                    }
                }
                var reconciled: [QueuedQuestion] = []
                reconciled.reserveCapacity(questions.count)
                for var question in questions {
                    guard !persistedQuestionIsDismissed(question.id) else { continue }
                    if questionAutomationOverrides[question.id] == nil,
                       let phase = persistedQuestionAutomation(question.id) {
                        questionAutomationOverrides[question.id] = phase
                        needsPublish = true
                    }
                    if let previous = previousByID[question.id] {
                        let sameRequest = previous.isSameRequest(as: question)
                        if sameRequest { question.reply = previous.reply }
                        else if let receipt = savedReply(question.id), !receipt.canRetry { question.reply = receipt }
                        if sameRequest { question.automation = previous.automation }
                    } else {
                        question.reply = savedReply(question.id)
                    }
                    reconciled.append(question)
                }
                session.queuedQuestions = reconciled
                questionsChanged = session.queuedQuestions != previousQuestions
                if questionsChanged { invalidateDuplicateQuestionIDs() }
                // Successful reads remain authoritative privately; an unchanged
                // list must not repaint every window just to tick a timestamp.
                if session.codexQuestionsObservedAt == nil || questionsChanged || previousError != nil || threadChanged {
                    session.codexQuestionsObservedAt = date
                }
                readableQuestionSessions.insert(session.id)
            } else {
                readableQuestionSessions.remove(session.id)
            }
            if questionsChanged || session.codexQuestionsError != previousError ||
               session.completion != previousCompletion || session.completionError != previousCompletionError ||
               session.codexQuestionsObservedAt != previousObservedAt ||
               readableQuestionSessions.contains(session.id) != wasReadable {
                needsPublish = true
            }
            sessions[session.id] = session
        }
        if needsPublish { publish() }
    }

    public func dismissQuestion(sessionID: String, questionID: String) throws {
        guard let session = sessions[sessionID], session.phase != .ended,
              session.questions.contains(where: { $0.id == questionID }) else { return }
        try store.set("dismissedQuestion:\(questionID)", "true")
        reserveQuestionSettingsCacheEntry(questionID)
        var settings = persistedQuestionSettings[questionID] ?? PersistedQuestionSettings()
        settings.dismissalLoaded = true; settings.dismissed = true
        persistedQuestionSettings[questionID] = settings
        sessions[sessionID]?.queuedQuestions?.removeAll { $0.id == questionID }
        invalidateDuplicateQuestionIDs()
        publish()
    }

    /// Only explicit metadata cleanup. No daemon, terminal, answer or queue writes.
    private func cleanPastQuestions(sessionID:String,object:JSONObject,restore:Bool) throws -> JSONObject {
        guard let session=sessions[sessionID],session.agent == .codex,session.phase != .ended,
              let supplied=object["questions"] as? [JSONObject],!supplied.isEmpty,supplied.count<=512 else {
            throw RemoteHTTPError(400,"정리할 지난 질문 목록을 다시 확인해주세요.")
        }
        var ids=Set<String>(),values:[String:String]=[:]
        for item in supplied {
            guard let id=item["id"] as? String,!id.isEmpty,id.utf8.count<=1024,ids.insert(id).inserted,
                  let token=item["token"] as? String,token.range(of:#"^[a-f0-9]{64}$"#,options:.regularExpression) != nil,
                  !replyingQuestions.contains(id),automaticQuestionReplies[id]?.sending != true else {
                throw RemoteHTTPError(409,"질문을 전달 중이거나 목록이 바뀌었습니다. 현재 질문을 다시 확인해주세요.")
            }
            let marker=PromptDetector.fingerprint(sessionID+"\u{0}"+token)
            if restore {
                guard store.value("cleanedQuestion:\(id)")==marker else {throw RemoteHTTPError(409,"이 Mac에서 정리한 질문만 되돌릴 수 있습니다.")}
            } else {
                guard let question=session.questions.first(where:{$0.id==id}),question.isPastForCleanup,
                      question.cleanupIdentity(sessionID:sessionID)==token else {
                    throw RemoteHTTPError(409,"새 질문이거나 내용·전송 상태가 바뀌었습니다. 목록을 갱신한 뒤 다시 정리해주세요.")
                }
                values["cleanedQuestion:\(id)"]=marker
            }
            values["dismissedQuestion:\(id)"]=restore ? "false":"true"
            values["questionAutomation:\(id)"]=QuestionAutomation.Phase.editing.rawValue
        }
        // Persist the entire observed batch before publishing any removal.
        try store.setValues(values)
        for id in ids {
            cancelAutomaticQuestionReply(id)
            persistedQuestionSettings.removeValue(forKey:id)
            questionAutomationOverrides[id] = .editing
            restoredQuestionIDs.insert(id)
        }
        if !restore {sessions[sessionID]?.queuedQuestions?.removeAll {ids.contains($0.id)}}
        invalidateDuplicateQuestionIDs();publish()
        return ["ok":true,"count":ids.count,"message":restore ? "지난 질문을 다시 표시합니다. 다음 질문 조회에 반영됩니다.":"지난 질문을 정리했습니다. 원본 대화와 대기 입력은 유지됩니다."]
    }

    func replyTerminalQuestion(_ session: AgentSession, object: JSONObject, automaticAuthorization: (@MainActor () throws -> Void)? = nil,
                                       authorizationSource: String = "현재 모델 자동 유지", permission: Bool = false, backgroundOnly: Bool = false,
                                       deletionAudit: AuditEvent? = nil) async throws -> JSONObject {
        func detect(_ raw: String) -> TerminalChoiceQuestion? {
            permission ? TerminalChoiceQuestion.detectPermission(raw, agent: session.agent) : TerminalChoiceQuestion.detect(raw, agent: session.agent)
        }
        guard let questionID = object["questionID"] as? String, let revision = object["revision"] as? String,
              let index = object["choice"] as? Int,
              let observed = remoteFrames[session.id], observed.frame.revision == revision,
              let question = detect(observed.raw),
              question.id == questionID, question.options.indices.contains(index) else {
            throw RemoteHTTPError(409, "질문이나 선택지가 바뀌었습니다. 현재 질문을 확인해주세요.", diagnostics: ["delivery": "not_started"])
        }
        let receiptKey = "terminalChoice:\(session.id):\(questionID)"
        guard savedReply(receiptKey) == nil || savedReply(receiptKey)?.canRetry == true,
              replyingQuestions.insert(receiptKey).inserted else {
            throw RemoteHTTPError(409, "이미 답변했거나 전송 결과를 확인해야 하는 질문입니다.", diagnostics: ["delivery": "unknown"])
        }
        defer { replyingQuestions.remove(receiptKey); publish() }
        var attempted = false
        func save(_ reply: QuestionReply) throws {
            let key = "questionReply:\(receiptKey)"
            let encoded = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
            if reply.phase == .queued, let deletionAudit {
                if try store.saveGroupDeletionReply(key: key, receipt: encoded, audit: deletionAudit) { rememberAuditEvent(deletionAudit) }
            } else {
                try store.set(key, encoded)
            }
            remoteTerminalChanges[session.id]?.notify()
        }
        do {
            let frame = try await remoteTerminal(sessionID: session.id, realtime: true, textOnly: backgroundOnly, requireFresh: backgroundOnly)
            let live = permission ? remoteFrames[session.id].flatMap { detect($0.raw) } : frame.question
            guard frame.revision == revision, let current = live, current.id == questionID,
                  frame.keys.contains("choice"), frame.inputReason == nil else {
                throw RemoteHTTPError(409, "질문이나 입력 연결이 바뀌었습니다. 현재 질문을 확인해주세요.", diagnostics: ["delivery": "not_started"])
            }
            try save(QuestionReply(phase: .sending, answer: question.options[index], message: "원본 질문의 선택을 전송하고 있습니다.", transport: .terminal))
            var input: JSONObject = ["sessionID": session.id, "revision": frame.revision, "questionID": questionID,
                                     "kind": "choice", "text": current.command(for: index)]
            if session.terminal == .orca, let stream = frame.streamID { input["relay"] = true; input["streamID"] = stream }
            attempted = true
            if permission { delegatedPermissionInputs.insert(session.id) }
            defer { delegatedPermissionInputs.remove(session.id) }
            if let automaticAuthorization { _ = try await remoteInput(input, automaticAuthorization: automaticAuthorization, authorizationSource: authorizationSource, backgroundOnly: backgroundOnly) }
            else { _ = try await remoteInput(input) }
            let message = "같은 원본 터미널에서 ‘\(question.options[index])’를 선택했습니다."
            try save(QuestionReply(phase: .queued, answer: question.options[index], message: message, transport: .terminal))
            return ["ok": true, "message": message]
        } catch {
            let uncertain = attempted && (error as? RemoteHTTPError)?.diagnostics?["delivery"] != "not_started"
            try? save(QuestionReply(phase: uncertain ? .uncertain : .failed, answer: question.options[index], message: error.localizedDescription, transport: .terminal))
            var diagnostics = (error as? RemoteHTTPError)?.diagnostics ?? [:]
            diagnostics["delivery"] = uncertain ? "unknown" : "not_started"
            throw RemoteHTTPError((error as? RemoteHTTPError)?.status ?? 409, error.localizedDescription, diagnostics: diagnostics)
        }
    }

    func savedReply(_ questionID: String) -> QuestionReply? {
        guard let json = store.value("questionReply:\(questionID)"),
              var reply = try? JSONDecoder().decode(QuestionReply.self, from: Data(json.utf8)) else { return nil }
        // This legacy error was thrown by lstat, before a socket or submission
        // existed. It is a proven non-write, unlike timeouts after dispatch.
        if reply.phase == .uncertain && reply.message == CodexQueueTransport.unavailableMessage {
            reply.phase = .failed
            reply.message = "이전 답변은 전송되지 않았습니다. 같은 원본 터미널로 다시 보낼 수 있습니다."
        }
        if reply.phase == .sending && !replyingQuestions.contains(questionID) {
            reply.phase = .uncertain
            reply.message = "이전 전송의 접수 결과를 확인하지 못했습니다. 터미널에서 확인해주세요."
        }
        return reply
    }

    private func setReply(_ reply: QuestionReply, sessionID: String, question: QueuedQuestion, persist: Bool) throws {
        guard let index = sessions[sessionID]?.queuedQuestions?.firstIndex(where: { $0.isSameRequest(as: question) }) else { return }
        if persist {
            try store.set("questionReply:\(question.id)", String(decoding: JSONEncoder().encode(reply), as: UTF8.self))
        }
        sessions[sessionID]?.queuedQuestions?[index].reply = reply
        publish()
    }

    func cancelAutomaticQuestionReply(_ questionID: String) {
        automaticQuestionReplies.removeValue(forKey: questionID)?.task.cancel()
    }

    public func beginQuestionReply(sessionID: String, questionID: String) throws {
        try holdQuestionAutomaticReply(sessionID: sessionID, questionID: questionID, phase: .editing)
    }

    public func cancelQuestionAutomaticReply(sessionID: String, questionID: String) throws {
        try holdQuestionAutomaticReply(sessionID: sessionID, questionID: questionID, phase: .cancelled)
    }

    private func holdQuestionAutomaticReply(sessionID: String, questionID: String, phase: QuestionAutomation.Phase) throws {
        guard let session = sessions[sessionID], session.phase != .ended,
              session.questions.contains(where: { $0.id == questionID }),
              questionAutomationOverrides[questionID] == nil else { return }
        // Stop the timer synchronously with the edit, even if saving fails.
        questionAutomationOverrides[questionID] = phase
        cancelAutomaticQuestionReply(questionID)
        publish()
        try store.set("questionAutomation:\(questionID)", phase.rawValue)
        reserveQuestionSettingsCacheEntry(questionID)
        var settings = persistedQuestionSettings[questionID] ?? PersistedQuestionSettings()
        settings.automationLoaded = true; settings.automation = phase
        persistedQuestionSettings[questionID] = settings
    }

    private func duplicateQuestionIDs(_ questions: [QueuedQuestion]) -> Set<String> {
        var firstIDs: [String: [String: String]] = [:], duplicates = Set<String>()
        for question in questions {
            let title = question.titleIdentity
            if let first = firstIDs[question.threadID]?[title] {
                duplicates.insert(first); duplicates.insert(question.id)
            } else { firstIDs[question.threadID, default: [:]][title] = question.id }
        }
        return duplicates
    }

    private func duplicateQuestionIDsBySession() -> [String: Set<String>] {
        guard duplicateQuestionIDsDirty else { return cachedDuplicateQuestionIDsBySession }
        var result: [String: Set<String>] = [:]
        for (id, session) in sessions {
            guard let questions = session.queuedQuestions, !questions.isEmpty else { continue }
            result[id] = duplicateQuestionIDs(questions)
        }
        cachedDuplicateQuestionIDsBySession = result
        duplicateQuestionIDsDirty = false
        return result
    }

    private func invalidateDuplicateQuestionIDs() { duplicateQuestionIDsDirty = true }

    private func questionAutomationBlock(_ question: QueuedQuestion, duplicates: Set<String>) -> QuestionAutomation.Phase? {
        if let override = questionAutomationOverrides[question.id] { return override }
        if duplicates.contains(question.id) { return .duplicate }
        if question.hasLaterUserMessage == true { return .needsReview }
        if restoredQuestionIDs.contains(question.id) { return .restored }
        return nil
    }

    private func automaticQuestionAnswer(sessionID: String, question: QueuedQuestion,
                                         confirmations: inout QuestionConfirmationCache) -> String? {
        // The reservation already owns the exact parsed answer for this request.
        // Unrelated publications must not repeat its label/permission analysis.
        if let pending = automaticQuestionReplies[question.id], pending.sessionID == sessionID,
           pending.question.isSameRequest(as: question) { return pending.answer }
        // Recording a decision does not send input. The timer waits for the
        // target's keyboard before dispatch even if no new frame is published.
        return confirmations.confirmation(sessionID: sessionID, question: question)?.answer
    }

    private func updateQuestionAutomationStates(duplicatesBySession: [String: Set<String>],
                                                confirmations: inout QuestionConfirmationCache) {
        // The map includes every nonempty queue, even if its duplicate set is
        // empty. Rows without questions have no automation state to project.
        for id in duplicatesBySession.keys {
            guard let session = sessions[id], let questions = session.queuedQuestions else { continue }
            let duplicates = duplicatesBySession[id] ?? []
            var updated: [QueuedQuestion]?
            for (index, original) in questions.enumerated() {
                var question = original
                question.automation = nil
                if session.phase != .ended && (question.reply == nil || question.reply?.phase == .cancelled) {
                    if let block = questionAutomationBlock(question, duplicates: duplicates) {
                        question.automation = QuestionAutomation(phase: block)
                    } else if session.automatic,
                              let answer = automaticQuestionAnswer(sessionID: id, question: question, confirmations: &confirmations) {
                        if snapshot.paused {
                            question.automation = QuestionAutomation(phase: .paused, answer: answer)
                        } else if let pending = automaticQuestionReplies[question.id] {
                            question.automation = QuestionAutomation(phase: .scheduled, deadline: pending.deadline, answer: answer)
                        } else if !session.canApprove || session.codexQuestionsError != nil || !readableQuestionSessions.contains(id) {
                            question.automation = QuestionAutomation(phase: .unavailable, answer: answer)
                        }
                    }
                }
                if question != original {
                    if updated == nil { updated = questions }
                    updated?[index] = question
                }
            }
            if let updated { sessions[id]?.queuedQuestions = updated }
        }
    }

    private func reconcileAutomaticQuestionReplies(duplicatesBySession: [String: Set<String>],
                                                   confirmations: inout QuestionConfirmationCache) {
        // A candidate needs a readable source with nonempty questions. Keep
        // processing existing reservations so a lost source cancels at once.
        guard !automaticQuestionReplies.isEmpty ||
            (!readableQuestionSessions.isEmpty && !duplicatesBySession.isEmpty) else { return }
        var candidates: [String: (sessionID: String, question: QueuedQuestion, answer: String)] = [:]
        if !questionAutomationStopped, !snapshot.paused {
            for session in sessions.values where session.agent == .codex && session.automatic && session.canApprove
                && session.codexQuestionsError == nil && readableQuestionSessions.contains(session.id) {
                let duplicates = duplicatesBySession[session.id] ?? []
                for var question in session.questions {
                    let pending = automaticQuestionReplies[question.id]
                    // Keep our reservation during preflight, but never automatically retry
                    // a failed, uncertain, queued, or manually submitted response.
                    guard questionAutomationBlock(question, duplicates: duplicates) == nil,
                          question.reply == nil || question.reply?.phase == .cancelled || (question.reply?.phase == .sending && pending?.sending == true),
                          let answer = automaticQuestionAnswer(sessionID: session.id, question: question, confirmations: &confirmations) else { continue }
                    question.reply = nil; question.automation = nil
                    candidates[question.id] = (session.id, question, answer)
                }
            }
        }
        for (id, pending) in automaticQuestionReplies {
            guard let candidate = candidates[id], candidate.sessionID == pending.sessionID,
                  candidate.question.isSameRequest(as: pending.question) else {
                cancelAutomaticQuestionReply(id)
                continue
            }
        }
        for (id, candidate) in candidates where automaticQuestionReplies[id] == nil && !replyingQuestions.contains(id) {
            let token = UUID()
            let delay = confirmationDelay, deadline = Date().addingTimeInterval(confirmationDelay)
            let task = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self else { return }
                while await self.nativeUserInputHasPriority(candidate.sessionID, backgroundOnly: self.sessions[candidate.sessionID]?.terminal == .terminal) {
                    guard !Task.isCancelled, self.automaticQuestionReplies[id]?.token == token else { return }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                guard !Task.isCancelled, self.automaticQuestionReplies[id]?.token == token else { return }
                self.automaticQuestionReplies[id]?.sending = true
                defer {
                    if self.automaticQuestionReplies[id]?.token == token {
                        self.automaticQuestionReplies.removeValue(forKey: id)
                    }
                    self.publish()
                }
                // The shared reply path publishes failures and reserves every dispatch.
                try? await self.sendQuestionReply(sessionID: candidate.sessionID, questionID: id,
                    answer: candidate.answer, automaticToken: token)
            }
            automaticQuestionReplies[id] = AutomaticQuestionReply(token: token, sessionID: candidate.sessionID,
                question: candidate.question, answer: candidate.answer, deadline: deadline, task: task)
        }
    }

    /// Manual replies remain available while automatic approval is paused.
    public func replyToQuestion(sessionID: String, questionID: String, answer: String) async throws {
        if automaticQuestionReplies[questionID]?.sessionID == sessionID {
            cancelAutomaticQuestionReply(questionID)
        }
        try await sendQuestionReply(sessionID: sessionID, questionID: questionID, answer: answer)
    }

    /// Only transient reads before dispatch may be retried. The answer remains
    /// single-use; an ambiguous write is never part of this recovery loop.
    private func prepareQuestionReply(_ session: AgentSession, question: QueuedQuestion, automaticToken: UUID?) async throws -> CodexReplyTarget {
        for attempt in 0...2 {
            guard !Task.isCancelled, !remoteInputStopped, !codexAccountInputHeld(session.id),
                  automaticToken == nil || !codexAccountContinuationHeld(session.id), let current = sessions[session.id], current.phase != .ended,
                  current.codexApprovalBinding?.threadID == session.codexApprovalBinding?.threadID,
                  current.questions.contains(where: { $0.isSameRequest(as: question) }) else {
                throw AppError.message("세션이나 질문이 바뀌어 전송 전에 멈췄습니다.")
            }
            if let token = automaticToken {
                guard !snapshot.paused, current.automatic, automaticQuestionReplies[question.id]?.token == token,
                      !(await nativeUserInputHasPriority(session.id, backgroundOnly: session.terminal == .terminal)),
                      !Task.isCancelled, questionAutomationOverrides[question.id] == nil else { throw CancellationError() }
            }
            do { return try await questionTransport.prepare(session, question) }
            catch {
                let http = error as? RemoteHTTPError
                let temporary = (error as? CodexHistoryReadError)?.isTemporary == true ||
                    (http?.diagnostics?["delivery"] == "not_started" && [408, 429, 500, 502, 503, 504].contains(http?.status ?? 0))
                guard attempt < 2, temporary else { throw error }
                try await Task.sleep(for: .milliseconds(attempt == 0 ? 60 : 180))
            }
        }
        throw AppError.message("Codex 응답 경로를 확인하지 못했습니다.")
    }

    /// Modal and history questions share a writer per session. This is separate
    /// from their durable request receipts: different calls can have identical text.
    package func reserveQuestionWriter(_ sessionID: String, timeout: TimeInterval = 20) async throws -> @MainActor () -> Void {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while let owner = questionWriters[sessionID] {
            try Task.checkCancellation()
            guard !remoteInputStopped else { throw CancellationError() }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            await owner.observe(initiallyPending: false).waitForChange(timeout: remaining)
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw AppError.message("이 세션의 앞선 질문 응답이 끝나지 않아 대기 시간이 지났습니다.")
            }
        }
        try Task.checkCancellation()
        guard !remoteInputStopped else { throw CancellationError() }
        let owner = RemoteTerminalChangeSignal(), key = "autoQuestionWriter:" + sessionID
        questionWriters[sessionID] = owner
        replyingQuestions.insert(key)
        return {
            guard self.questionWriters[sessionID] === owner else { return }
            self.questionWriters.removeValue(forKey: sessionID)
            self.replyingQuestions.remove(key)
            owner.notify()
        }
    }

    /// Queuing acknowledges receipt, not delivery to the running turn.
    /// Uncertain submissions are not retried, including after an app restart.
    private func sendQuestionReply(sessionID: String, questionID: String, answer: String, automaticToken: UUID? = nil) async throws {
        let release = try await reserveQuestionWriter(sessionID)
        defer { release() }
        try Task.checkCancellation()
        guard let session = sessions[sessionID], session.agent == .codex, session.phase != .ended,
              let question = session.questions.first(where: { $0.id == questionID }),
              question.reply == nil || question.reply?.canRetry == true,
              replyingQuestions.insert(questionID).inserted else {
            throw AppError.message("이미 전송 중이거나 처리한 질문입니다. 현재 상태를 확인해주세요.")
        }
        defer {
            replyingQuestions.remove(questionID)
            publish()
        }
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let sending = QuestionReply(phase: .sending, answer: answer, message: "Codex 응답 경로를 확인하고 있습니다…")
        var launched = false
        var audit: AuditEvent?
        do {
            let message = try CodexReplyTransport.message(question: question, answer: answer)
            try setReply(sending, sessionID: sessionID, question: question, persist: false)
            let target = try await prepareQuestionReply(session, question: question, automaticToken: automaticToken)
            guard !Task.isCancelled, !remoteInputStopped, !codexAccountInputHeld(sessionID), target.threadID == question.threadID, let current = sessions[sessionID], current.phase != .ended,
                  current.codexApprovalBinding?.threadID == session.codexApprovalBinding?.threadID,
                  current.questions.contains(where: { $0.isSameRequest(as: question) }) else {
                throw AppError.message("세션이나 질문이 바뀌었습니다. 목록을 새로고침해주세요.")
            }
            if let automaticToken {
                guard !Task.isCancelled, !snapshot.paused, !codexAccountContinuationHeld(sessionID), current.automatic, current.canApprove,
                      !(await nativeUserInputHasPriority(sessionID, backgroundOnly: session.terminal == .terminal)), !Task.isCancelled,
                      automaticQuestionReplies[questionID]?.token == automaticToken else {
                    throw AppError.message("자동 응답이 취소되었습니다. 필요하면 직접 답변을 보내주세요.")
                }
                if let reason = target.automaticReplyUnavailableReason { throw AppError.message(reason) }
            }
            let event = AuditEvent(sessionID: sessionID, summary: question.summary, outcome: "답변 전송 준비",
                source: automaticToken == nil ? "Codex 질문 응답" : "Codex 질문 자동 응답", context: AuditContext(session: session),
                tool: "request_user_input_async", request: question.summary, answer: answer)
            guard log(event, session: session) else { throw AppError.message("답변 내역을 저장하지 못해 전송하지 않았습니다.") }
            audit = event
            // A crash after this reservation requires verification, never an automatic resend.
            try setReply(sending, sessionID: sessionID, question: question, persist: true)
            let reply: QuestionReply
            if target.queueAvailable {
                launched = true
                let queueID = try await questionTransport.send(target, message)
                reply = QuestionReply(phase: .queued, answer: answer,
                    message: "답변을 Codex 대기열에 등록했습니다. Codex가 받을 차례가 되면 전달됩니다.", queueID: queueID)
            } else {
                let background = session.terminal == .terminal && screenAdapters[.terminal]?.backgroundInput != nil &&
                    (automaticToken != nil || screenAdapters[.terminal]?.terminalIsInBackground() == true)
                let frame = try await remoteTerminal(sessionID: sessionID, realtime: true, textOnly: background, requireFresh: background)
                launched = true
                _ = try await sendOriginalTerminalMessage(session, object: ["text": message, "revision": frame.revision],
                    textOnly: background, backgroundOnly: background, questionAuthorization: {
                        try Task.checkCancellation()
                        guard !self.remoteInputStopped, let current = self.sessions[sessionID], current.phase != .ended,
                              current.questions.contains(where: { $0.isSameRequest(as: question) }) else { throw CancellationError() }
                        if let automaticToken {
                            guard !self.snapshot.paused, current.canApprove, self.effectiveAutomatic(sessionID), !self.codexAccountContinuationHeld(sessionID),
                                  self.automaticQuestionReplies[questionID]?.token == automaticToken,
                                  self.questionAutomationOverrides[questionID] == nil else { throw CancellationError() }
                        }
                    }, preflight: { frame in
                    guard CodexStatusIdentity.canQuery(frame.screen) else {
                        throw RemoteHTTPError(409, "원래 Codex 입력창이 비어 있어야 답변을 보낼 수 있습니다. 작성 중인 내용을 확인해주세요.")
                    }
                    let verified = try await self.prepareQuestionReply(session, question: question, automaticToken: automaticToken)
                    guard verified.threadID == question.threadID,
                          self.sessions[sessionID]?.questions.contains(where: { $0.isSameRequest(as: question) }) == true else {
                        throw RemoteHTTPError(409, "질문이나 대화가 바뀌어 답변하지 않았습니다.")
                    }
                    if let automaticToken {
                        guard !Task.isCancelled, !self.snapshot.paused, self.sessions[sessionID]?.automatic == true,
                              !(await self.nativeUserInputHasPriority(sessionID, backgroundOnly: session.terminal == .terminal)), !Task.isCancelled,
                              self.automaticQuestionReplies[questionID]?.token == automaticToken,
                              verified.automaticReplyUnavailableReason == nil else {
                            throw RemoteHTTPError(409, "자동 응답이 취소되었습니다. 필요하면 직접 답변해주세요.")
                        }
                    }
                })
                reply = QuestionReply(phase: .queued, answer: answer,
                    message: "같은 원본 터미널에 답변을 전달했습니다. Codex가 응답할 차례에 처리합니다.", transport: .terminal)
            }
            do { try setReply(reply, sessionID: sessionID, question: question, persist: true) }
            catch {
                snapshot.health.auditError = error.localizedDescription
                try setReply(reply, sessionID: sessionID, question: question, persist: false)
            }
            audit?.outcome = reply.transport == .terminal ? "답변 원본 터미널 전달" : "답변 대기열 등록"
            if let audit { log(audit, session: session) }
        } catch {
            if (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started" { launched = false }
            let cancelled = automaticToken.map { !launched && (Task.isCancelled || nativeUserInputHasPriority(sessionID) || automaticQuestionReplies[questionID]?.token != $0) } ?? false
            let reply = QuestionReply(phase: cancelled ? .cancelled : (launched ? .uncertain : .failed), answer: answer,
                message: cancelled ? "전송 전에 자동 응답을 멈췄습니다." : error.localizedDescription)
            do { try setReply(reply, sessionID: sessionID, question: question, persist: true) }
            catch { try? setReply(reply, sessionID: sessionID, question: question, persist: false) }
            audit?.outcome = launched ? "답변 접수 확인 필요" : "답변 전송 전 중단"
            if let audit { log(audit, session: session) }
            throw error
        }
    }

    nonisolated package static func observationIsCurrent(age: TimeInterval, ipcDelayed: Bool) -> Bool {
        age <= 10 || (ipcDelayed && age < 25)
    }

    public func updateDiscovery(_ found: [AgentSession], records: [ProcessRecord], directories: [String: String] = [:], claudeRegistrations: [ClaudeSessionRegistration]? = nil, agyIDs: [String: String] = [:], capturedUptime: TimeInterval? = nil) {
        let wasReadyForStaleReconcile = agyDiscoveryObserved && !hasUnidentifiedActiveAgySession
        let cutoff = capturedUptime ?? ProcessInfo.processInfo.systemUptime
        let isStaleEvictedAgy = { (key: String) -> Bool in
            cutoff < self.endedAgyEvictionWatermark &&
                self.agyKnownProcessRecords[key] == nil &&
                (self.sessions[key]?.agent != .agy || self.sessions[key]?.phase == .ended)
        }
        var freshAgyDiscoveryKeys = Set<String>()
        for record in records where record.agent == .agy {
            if let endedAt = endedAgySessionUptimes[record.key], endedAt > cutoff { continue }
            if isStaleEvictedAgy(record.key) { continue }
            endedAgySessionKeys.remove(record.key)
            endedAgySessionUptimes.removeValue(forKey: record.key)
            let prevUptime = agyKnownProcessRecords[record.key]?.observedUptime ?? 0
            let prevConvUptime = max(agyConversationObservedUptime[record.key] ?? 0, max(prevUptime, agySessionObservedUptime[record.key] ?? 0))
            agyKnownProcessRecords[record.key] = (record, max(prevUptime, cutoff))
            agySessionObservedUptime[record.key] = max(agySessionObservedUptime[record.key] ?? 0, cutoff)
            guard cutoff >= prevConvUptime else { continue }
            freshAgyDiscoveryKeys.insert(record.key)
            agyConversationObservedUptime[record.key] = cutoff
            if let id = agyIDs[record.key], !id.isEmpty {
                let normalized = id.lowercased()
                agyDiscoveredConversations[record.key] = normalized
                // Invalidate any older hook conversation ID (including on nested PIDs) once a newer
                // open-file observation proves this PID switched to a different conversation.
                if let event = agyEvents[record.key],
                   event.observedUptime <= cutoff,
                   event.conversationId.lowercased() != normalized {
                    revokeAgyLease(record.key)
                    agyEvents.removeValue(forKey: record.key)
                    sessions[record.key]?.setPhase(.unknown, detail: "agy 대화 상태를 확인하고 있습니다.")
                    sessions[record.key]?.channel = ApprovalChannel.none
                }
                let activeConv = agyEvents[record.key]?.conversationId ?? normalized
                pruneAgyCleanSessions(forSessionID: record.key, preservingConversationID: activeConv)
            } else {
                agyDiscoveredConversations.removeValue(forKey: record.key)
                if agyEvents[record.key] == nil {
                    pruneAgyCleanSessions(forSessionID: record.key)
                }
            }
        }
        let privateTTYs=agentAccounts.privateTTYs
        let found=found.filter{!privateTTYs.contains($0.tty)}
        pruneExpiredRemoteFrames()
        let previousPolling = pollingIdentities()
        let previousCodex = Set(sessions.values.lazy.filter { $0.agent == .codex && $0.phase != .ended }.map(\.id))
        let recordsChanged = !bridges.isEmpty && self.records != records
        let previousSessions = sessions
        self.records = records
        if restoredCodexHomesPending, !records.isEmpty {
            restoredCodexHomesPending = false
            pruneRestoredCodexHomes(records)
        }
        let codexPIDs = Set(found.lazy.filter { $0.agent == .codex }.map(\.pid))
        foregroundCodexSessions = Set(records.lazy.filter { codexPIDs.contains($0.pid) && $0.isForeground }.map(\.key))
        let managed = found.filter { value in
            guard value.agent != .shell else { return false }
            if value.agent == .agy {
                if let endedAt = endedAgySessionUptimes[value.id], endedAt > cutoff { return false }
                if isStaleEvictedAgy(value.id) { return false }
            }
            if let id = ptySessionBindings[value.id], let terminal = try? managedPTY.terminal(id), !terminal.isRunning { return false }
            return true
        }.map { value -> AgentSession in
            var session = value
            if let owned = managedPTY.owned(tty: session.tty) {
                session.terminal = .pty; session.hostName = "PTY"; session.hostBundleID = "local.autoapprove.mac"
                ptySessionBindings[session.id] = owned.descriptor.ptyID
            } else { ptySessionBindings.removeValue(forKey: session.id) }
            return session
        }
        var live = Set<String>(), liveCodex = Set<String>()
        live.reserveCapacity(managed.count); liveCodex.reserveCapacity(managed.count)
        for session in managed {
            live.insert(session.id)
            if session.agent == .codex { liveCodex.insert(session.id) }
        }
        groupBlockedGoals.formIntersection(live)
        if !records.isEmpty, !codexDirectories.isEmpty {
            saveCodexDirectories(codexDirectories.filter { liveCodex.contains($0.key) })
        }
        claudePromptChannels = claudePromptChannels.filter { live.contains($0.key) }
        claudePromptAutomatic = claudePromptAutomatic.filter { live.contains($0.key) }
        for record in records where live.contains(record.key) && record.agent == .claude && claudePromptChannels[record.key] == nil {
            let environment = ProcessDiscovery.environmentCache.environment(record, reader: ProcessEnvironment.read)
            claudePromptChannels[record.key] = environment[ClaudePromptBridge.key]
        }
        let liveTmuxHandles = Set(managed.compactMap(\.tmuxHandle))
        if retainedTmuxHandles != liveTmuxHandles {
            tmuxRelay.retain(handles: liveTmuxHandles)
            retainedTmuxHandles = liveTmuxHandles
        }
        ptySessionBindings = ptySessionBindings.filter { live.contains($0.key) || (try? managedPTY.terminal($0.value).isRunning) == false }
        if retainedDiscoverySessionIDs != live {
            codexCompletions.retain(sessionIDs: live)
            codexTurns = codexTurns.filter { live.contains($0.key) }
            claudeHookObservedAt = claudeHookObservedAt.filter { live.contains($0.key) }
            retainedDiscoverySessionIDs = live
        }
        var recoveryProcesses: [Int32:ProcessRecord]?
        for var session in managed {
            let discoveredDirectory = directories[session.id] ?? session.cwd
            if var existing = sessions[session.id], existing.pid == session.pid, existing.started == session.started,
               existing.agent == session.agent {
                existing.tty = session.tty
                if existing.bridgeID == nil { existing.terminal = session.terminal }
                existing.hostName = session.hostName; existing.hostBundleID = session.hostBundleID; existing.orcaHandle = session.orcaHandle
                existing.tmuxHandle = session.tmuxHandle
                session = existing
            }
            if !discoveredDirectory.isEmpty, session.cwd != discoveredDirectory {
                session.cwd = discoveredDirectory; session.gitBranch = nil
            }
            if session.phase == .ended {
                session.setPhase(.unknown, detail: "새 상태를 확인하고 있습니다.")
                session.channel = .none
                session.automatic = store.value("automatic:" + session.id) == "true"
            }
            if sessions[session.id] == nil {
                if session.queuedQuestions?.isEmpty == false { invalidateDuplicateQuestionIDs() }
                restorePreferences(&session)
                if let owned = managedPTY.owned(tty: session.tty), ptyAutomatic[owned.descriptor.ptyID] == true {
                    session.automatic = true
                    try? store.set("automatic:\(session.id)", "true")
                }
                session.detail = Self.connectionGuide(session)
            }
            if session.agent == .agy {
                endedAgySessionKeys.remove(session.id)
                endedAgySessionUptimes.removeValue(forKey: session.id)
                let prevManagedConvUptime = max(agyConversationObservedUptime[session.id] ?? 0, agySessionObservedUptime[session.id] ?? 0)
                let isFreshManagedDiscovery = freshAgyDiscoveryKeys.contains(session.id) || cutoff >= prevManagedConvUptime
                agySessionObservedUptime[session.id] = max(agySessionObservedUptime[session.id] ?? 0, cutoff)
                let previousConversation = sessions[session.id]?.providerID
                let previousCWD = sessions[session.id]?.cwd
                if let event = agyEvents[session.id] {
                    applyAgyState(event, to: &session)
                } else if isFreshManagedDiscovery {
                    agyConversationObservedUptime[session.id] = max(agyConversationObservedUptime[session.id] ?? 0, cutoff)
                    session.providerID = agyIDs[session.id]
                    if let id = agyIDs[session.id], !id.isEmpty {
                        agyDiscoveredConversations[session.id] = id.lowercased()
                    } else {
                        agyDiscoveredConversations.removeValue(forKey: session.id)
                    }
                } else {
                    // Stale discovery snapshot: preserve newer conversation ID already known for this live PID.
                    session.providerID = previousConversation ?? agyDiscoveredConversations[session.id]
                }
                if previousConversation?.lowercased() != session.providerID?.lowercased() {
                    pruneAgyCleanSessions(forSessionID: session.id, preservingConversationID: session.providerID)
                    revokeAgyLease(session.id)
                } else if previousCWD != nil && previousCWD != session.cwd {
                    revokeAgyLease(session.id)
                }
            }
            if let old = sessions[session.id],
               old.pid != session.pid || old.started != session.started || old.tty != session.tty || old.cwd != session.cwd || old.agent != session.agent {
                discardGroupMCPIdentities(for: session.id)
                codexConnectionIndicators.removeValue(forKey: session.id)
                groupStatusIdentities.removeValue(forKey: session.id)
                profileConversations.removeValue(forKey: session.id)
                profileConversationQueries.removeValue(forKey: session.id)
                groupConnectionObservation = nil
                groupConversationStarts.removeValue(forKey: session.id)
                if old.pid != session.pid || old.started != session.started {
                    invalidatedGroupConversationIDs.removeValue(forKey: session.id)
                }
            }
            if sessions[session.id] != session { sessions[session.id] = session }
            rememberExitContext(session,records:records,byPID:&recoveryProcesses)
        }
        let endedUptimes = endedAgySessionUptimes
        let liveAgyRecordKeys = Set(records.lazy.filter {
            $0.agent == .agy && (endedUptimes[$0.key] ?? 0) <= cutoff && !isStaleEvictedAgy($0.key)
        }.map(\.key))
        for key in Array(sessions.keys) where key.hasPrefix("process:") && !live.contains(key) {
            if sessions[key]?.agent == .agy {
                let observedAt = max(agySessionObservedUptime[key] ?? 0, agyEvents[key]?.observedUptime ?? 0)
                if observedAt > cutoff { continue }
            }
            let stillLiveRawAgy = sessions[key]?.agent == .agy && liveAgyRecordKeys.contains(key)
            let newlyEnded = sessions[key]?.phase != .ended
            if newlyEnded {
                if !stillLiveRawAgy { retiredProviderIDs.removeValue(forKey: key) }
                prepareExitRecovery(key)
                discardGroupMCPIdentities(for: key)
                codexConnectionIndicators.removeValue(forKey: key)
                groupStatusIdentities.removeValue(forKey: key)
                invalidatedGroupConversationIDs.removeValue(forKey: key)
                groupConnectionObservation = nil
                groupConversationStarts.removeValue(forKey: key)
            }
            sessions[key]?.setPhase(.ended, detail: "프로세스가 종료되었습니다."); sessions[key]?.channel = .none; sessions[key]?.automatic = false
            if sessions[key]?.queuedQuestions?.isEmpty == false { invalidateDuplicateQuestionIDs() }
            sessions[key]?.queuedQuestions = []; sessions[key]?.codexQuestionsError = nil
            if stillLiveRawAgy {
                // Process is still alive in raw records (e.g. excluded from managed list due to nesting/filtering);
                // keep its hook/guard ownership alive, sync its conversation ID so the ended UI row never holds
                // a stale `providerID`, and NEVER mark it ended in `endedAgySessionKeys`.
                sessions[key]?.providerID = agyDiscoveredConversations[key]
                revokeAgyLease(key)
            } else {
                if sessions[key]?.agent == .agy && (newlyEnded || agyKnownProcessRecords[key] != nil || agyEvents[key] != nil) {
                    endedAgySessionKeys.insert(key)
                    endedAgySessionUptimes[key] = max(endedAgySessionUptimes[key] ?? 0, cutoff)
                    agySessionObservedUptime.removeValue(forKey: key)
                    agyConversationObservedUptime.removeValue(forKey: key)
                    agyKnownProcessRecords.removeValue(forKey: key)
                    agyDiscoveredConversations.removeValue(forKey: key)
                    pruneAgyCleanSessions(forSessionID: key)
                }
                agyEvents.removeValue(forKey: key)
                agyScreenReservations.removeValue(forKey: key)
                revokeAgyLease(key)
            }
            claudeWorkIDs.removeValue(forKey: key)
            clearScreen(key, keepRemote: false); capacityStates.removeValue(forKey: key)
            if newlyEnded, sessions[key]?.interruption != nil { persistInterruption(key); saveExitRecoveries() }
        }
        // Clean up nested/hook-only agy processes that exited BEFORE this process snapshot was captured.
        // Any agy process observed alive (by a newer discovery or hook) AFTER `cutoff` must stay live.
        for (key, entry) in Array(agyKnownProcessRecords) where !live.contains(key) && !liveAgyRecordKeys.contains(key) {
            let observedAt = max(entry.observedUptime, max(agySessionObservedUptime[key] ?? 0, agyEvents[key]?.observedUptime ?? 0))
            guard observedAt <= cutoff else { continue }
            agyKnownProcessRecords.removeValue(forKey: key)
            agyDiscoveredConversations.removeValue(forKey: key)
            agySessionObservedUptime.removeValue(forKey: key)
            agyConversationObservedUptime.removeValue(forKey: key)
            pruneAgyCleanSessions(forSessionID: key)
            // Always record exit uptime even for raw-only agy records without hooks/sessions so older
            // snapshots cannot resurrect them later.
            endedAgySessionUptimes[key] = max(endedAgySessionUptimes[key] ?? 0, cutoff)
            if agyEvents.removeValue(forKey: key) != nil || sessions[key]?.agent == .agy {
                agyScreenReservations.removeValue(forKey: key)
                revokeAgyLease(key)
                endedAgySessionKeys.insert(key)
            }
        }
        for (key, state) in Array(agyEvents) where !live.contains(key) && !liveAgyRecordKeys.contains(key) {
            let observedAt = max(agySessionObservedUptime[key] ?? 0, state.observedUptime)
            guard observedAt <= cutoff else { continue }
            agyEvents.removeValue(forKey: key)
            agySessionObservedUptime.removeValue(forKey: key)
            agyConversationObservedUptime.removeValue(forKey: key)
            agyKnownProcessRecords.removeValue(forKey: key)
            agyDiscoveredConversations.removeValue(forKey: key)
            agyScreenReservations.removeValue(forKey: key)
            pruneAgyCleanSessions(forSessionID: key)
            revokeAgyLease(key)
            endedAgySessionKeys.insert(key)
            endedAgySessionUptimes[key] = max(endedAgySessionUptimes[key] ?? 0, cutoff)
        }
        pruneEndedAgySessions(now: max(ProcessInfo.processInfo.systemUptime, cutoff))
        pruneAgyConversationMetadata()
        agyDiscoveryObserved = true
        let nowReadyForStaleReconcile = !hasUnidentifiedActiveAgySession
        if !wasReadyForStaleReconcile && nowReadyForStaleReconcile,
           !isAgyGloballyHeld, agyUnconfirmedReceipts.count >= 200 {
            scheduleAgyReceiptReconciliation(conversations: allUnconfirmedAgyConversations())
        }
        let registrations = claudeRegistrations ?? claudeRegistryReader(records)
        reconcileClaudeParents(registrations: registrations)
        reconcileClaudeActivities(registrations)
        if !bridges.isEmpty {
            let bindings = sessions.mapValues(BridgeBinding.init)
            if recordsChanged || lastDiscoveryBridgeBindings != bindings {
                for (bridge, terminals) in bridges { matchBridge(bridge, terminals: terminals) }
                lastDiscoveryBridgeBindings = sessions.mapValues(BridgeBinding.init)
            }
        }
        for (id, observed) in screenObservedAt where Date().timeIntervalSince(observed) > 10 {
            if let session = sessions[id], session.channel != .hook {
                if let host = ScreenHost(kind: session.terminal), screenAdapters[host]?.usesHostIPC == true,
                   let connection = screenConnections[host], connection.enabled, !connection.permissionBlocked,
                   connection.lastIPCReadDelay.map({ $0 >= observed }) == true || AutomationIPC.shared.cooldownRemaining(host.title) > 0,
                   Self.observationIsCurrent(age: Date().timeIntervalSince(observed), ipcDelayed: true) {
                    continue
                }
                sessions[id]?.setPhase(.unknown, detail: "새 화면을 받지 못해 현재 상태를 확인할 수 없습니다.")
                screens.removeValue(forKey: id); activityTrackers.removeValue(forKey: id)
            }
        }
        synchronizePTYContainers()
        reconcileCodexApprovalTasks()
        let nextPolling = pollingIdentities()
        for host in ScreenHost.allCases where previousPolling[host] != nextPolling[host] {
            unchangedScreenReads[host] = 0
            let added = (nextPolling[host] ?? []).subtracting(previousPolling[host] ?? [])
            requestScreenRefresh(host, ids: Set(added.map(\.sessionID)))
        }
        updateSessionMonitoringActivity()
        if previousPolling != nextPolling {
            let monitored = Set(nextPolling.values.flatMap { $0.map(\.sessionID) })
            screenReadAt = screenReadAt.filter { monitored.contains($0.key) }
            approvalScreenRequestedAt = approvalScreenRequestedAt.filter { monitored.contains($0.key) }
            unchangedSessionReads = unchangedSessionReads.filter { monitored.contains($0.key) }
            screenReadSucceeded.formIntersection(monitored)
            lastConfirmedScreenRead = lastConfirmedScreenRead.filter { monitored.contains($0.key) }
        }
        if previousCodex != liveCodex {
            readableQuestionSessions.formIntersection(liveCodex)
            questionThreadBySession = questionThreadBySession.filter { liveCodex.contains($0.key) }
            historyPollSignal.notify()
        }
        for id in Array(exitRecoveries.keys) where sessions[id]?.phase == .ended {
            advanceExitRecovery(id, records: records, byPID: &recoveryProcesses)
        }
        let groupCandidates = Set(sessions.values.lazy.filter { $0.phase != .ended }.map(\.id))
        for key in profileClearOrigins.keys where !groupCandidates.contains(key) {
            profileClearOrigins.removeValue(forKey: key); profileClearReads.removeValue(forKey: key)?.cancel()
        }
        if groupCandidates != groupBadgeSessionIDs || Date().timeIntervalSince(groupBadgeRefreshedAt) >= 60 {
            groupBadgeSessionIDs = groupCandidates
            refreshSessionGroupBadges()
        }
        if !groupClearDiscoveryReady {
            groupClearDiscoveryReady = true
            if let jobs = try? loadGroupClears() {
                // A resumed Codex process can still advertise its pre-clear rollout on app restart.
                let saved = (try? SessionGroupStore(directory: paths.directory).load()) ?? []
                var restored = Set<String>()
                var reservations = try? groupOrchestration()
                for job in jobs.reversed() {
                    for target in job.targets where restored.insert(target.runtimeID).inserted {
                        let at = target.issuedAt ?? job.createdAt
                        guard target.phase == "completed", groupStatusIdentities[target.runtimeID] == nil,
                              let group = saved.first(where: { $0.id == job.groupID }),
                              let member = group.members.first(where: { $0.id == target.memberID }),
                              member.providerHome == target.providerHome,
                              let next = target.afterID.flatMap(UUID.init(uuidString:)),
                              !isRetiredCodexConversation(target.runtimeID, id: next),
                              codexDirectories[target.runtimeID].map({ $0.id == next || $0.id == UUID(uuidString: target.beforeID) }) ?? true,
                              sessions[target.runtimeID]?.providerID.flatMap(UUID.init(uuidString:)).map({ $0 == next || $0 == UUID(uuidString: target.beforeID) }) ?? true,
                              let live = recordClearedConversation(target, member: member, at: at) else { continue }
                        reservations?.rebindQueuedAfterClear(groupID: group.id, memberID: member.id, runtime: live.id,
                            previous: target.beforeID, current: member.conversationID, savedID: target.savedID,
                            request: job.id, recovering: true)
                        autosaveClearedConversation(live,
                                                    previous: [target.beforeID, target.savedID], groupID: job.groupID, memberID: target.memberID,
                                                    at: at)
                    }
                }
                if let reservations, reservations != groupOrchestrationCache {
                    try? saveGroupOrchestration(reservations)
                }
                if jobs.contains(where: { !$0.done }) { scheduleGroupClears() }
            }
        }
        // Active approval, capacity and activity projections can expire even
        // when the process inventory and the underlying session rows stay equal.
        let hasProjectionWork = !inboxes.isEmpty || !capacityStates.isEmpty || !liveClaudeHooks.isEmpty ||
            !claudePromptChannels.isEmpty || !claudeParents.isEmpty || !registrations.isEmpty ||
            !sessionGroupBadges.isEmpty || !automaticQuestionReplies.isEmpty ||
            sessions.values.contains {
                $0.codexActivity != nil || $0.codexApprovalBinding != nil || $0.completion != nil ||
                $0.queuedQuestions?.isEmpty == false || $0.interruption != nil || $0.pendingSummary != nil ||
                $0.systemSafety != nil || $0.claudeApprovals?.isEmpty == false || $0.capacityResume != nil ||
                $0.agent == .claude
            }
        if hasProjectionWork || sessions != previousSessions || snapshot.sessions.count != sessions.count {
            publish()
        }
    }

    /// Discard pending automation synchronously. The original CLI, user drafts,
    /// saved policy and receipts for already dispatched input are not restarted.
    @discardableResult public func resetAutomation(_ id: String) throws -> AutomationResetResult {
        guard !remoteInputStopped, let selected = sessions[id], selected.phase != .ended else {
            throw AppError.message("실행 중인 세션을 선택해주세요.")
        }
        return resetAutomation(members: Set(groupIDs(id)), selected: selected, allSessions: false)
    }

    /// One actor transaction for every session, including orphaned/ended work.
    /// This never restarts the original CLIs or changes their saved policy.
    @discardableResult public func resetAllAutomation() throws -> AutomationResetResult {
        guard !remoteInputStopped else { throw AppError.message("앱이 종료 중입니다. 다시 실행한 뒤 초기화해주세요.") }
        var members = Set(sessions.keys)
        members.formUnion(automationRuntime.sessionIDs)
        members.formUnion(screens.keys); members.formUnion(screenAnalyses.keys)
        members.formUnion(activityTrackers.keys); members.formUnion(screenObservedAt.keys)
        members.formUnion(capacityStates.keys); members.formUnion(exitRecoveries.keys)
        members.formUnion(exitRecoveryTasks.keys); members.formUnion(terminalChoiceTasks.keys)
        members.formUnion(systemSafetyStates.keys); members.formUnion(systemSafetyTasks.keys)
        members.formUnion(resetApprovalReceipts.keys); members.formUnion(remoteInputUntil.keys)
        members.formUnion(remoteStreams.keys); members.formUnion(answeredTerminalChoices.keys)
        members.formUnion(remoteScreenReads.keys); members.formUnion(remoteInitialReads.keys)
        members.formUnion(remoteObservedScreens.keys); members.formUnion(remoteFrames.keys)
        members.formUnion(remoteMonitorFrames.keys)
        members.formUnion(automaticQuestionReplies.values.map(\.sessionID))
        members.formUnion(liveClaudeHooks.values.map { $0.request.sessionID })
        return resetAutomation(members: members, selected: nil, allSessions: true)
    }

    private func resetAutomation(members: Set<String>, selected: AgentSession?, allSessions: Bool) -> AutomationResetResult {
        noticeKeyCache = nil
        var busy = automaticInputSessions
        busy.formUnion(systemSafetyTasks.keys)
        busy.formUnion(capacityStates.compactMap { $0.value.phase == .sending ? $0.key : nil })
        busy.formUnion(pendingActions.values.map(\.sessionID))
        let awaitingDelivery = !members.isDisjoint(with: busy.union(remoteInputSessions)) ||
            automaticQuestionReplies.values.contains { members.contains($0.sessionID) && $0.sending }
        var cancelledTasks = allSessions ? automationRuntime.resetAll() : 0
        let questionIDs = automaticQuestionReplies.compactMap { members.contains($0.value.sessionID) ? $0.key : nil }
        for questionID in questionIDs { cancelledTasks += 1; cancelAutomaticQuestionReply(questionID) }
        let hookIDs = liveClaudeHooks.compactMap { members.contains($0.value.request.sessionID) ? $0.key : nil }
        for requestID in hookIDs { removeLiveClaudeHook(requestID) }
        if allSessions { automationNeedsFreshScreen.removeAll(); persistedQuestionSettings.removeAll() }
        var hosts = Set<ScreenHost>()
        for member in members {
            if !allSessions { cancelledTasks += automationRuntime.reset(member) }
            if let state = screens[member], let dispatchID = state.dispatchID, busy.contains(member) {
                resetApprovalReceipts[member] = ResetApprovalReceipt(dispatchID: dispatchID,
                    generation: state.generation, requestIdentity: state.prompt.requestIdentity)
            } else if !busy.contains(member) { resetApprovalReceipts.removeValue(forKey: member) }
            if terminalChoiceTasks[member] != nil { cancelledTasks += 1 }
            cancelTerminalChoice(member)
            systemSafetyTasks.removeValue(forKey: member)
            // Editing/cancellation and submission receipts are user intent, not
            // disposable automation. Reload their small caches on the next read.
            if !allSessions {
                for question in sessions[member]?.questions ?? [] { persistedQuestionSettings.removeValue(forKey: question.id) }
            }
            readableQuestionSessions.remove(member)
            capacityStates.removeValue(forKey: member)
            exitRecoveryTasks.removeValue(forKey: member)?.cancel()
            exitRecoveries.removeValue(forKey: member)
            exitLaunchReads.removeValue(forKey: member)?.cancel()
            remoteInputUntil.removeValue(forKey: member)
            answeredTerminalChoices.removeValue(forKey: member)
            // An interrupted safety write cannot become another Escape or paste.
            var safetyReceipt = systemSafetyStates[member].flatMap { $0.notice.phase == .uncertain ? $0 : nil }
            if var state = systemSafetyStates[member],
               [.cancelling, .typing, .draft, .submitting].contains(state.notice.phase) {
                state.notice.phase = .uncertain
                state.notice.message = "자동화를 초기화했습니다. 이미 전달 중이던 보호 입력은 반복하지 않습니다. 원본 화면을 확인해주세요."
                safetyReceipt = state
                do { try saveSystemSafety(member, state) }
                catch { snapshot.health.auditError = "초기화한 보호 입력의 확인 기록을 저장하지 못했습니다. " + error.localizedDescription }
            }
            systemSafetyStates.removeValue(forKey: member)
            sessions[member]?.systemSafety = nil
            // Keep this minimal receipt even if SQLite is unavailable. Losing
            // it must never turn an unknown paste into a second write.
            if let safetyReceipt { systemSafetyStates[member] = safetyReceipt; sessions[member]?.systemSafety = safetyReceipt.notice }
            clearScreen(member, keepRemote: false)
            remoteStreams.removeValue(forKey: member)
            if let session = sessions[member], session.phase != .ended {
                automationNeedsFreshScreen.insert(member)
                if let host = ScreenHost(kind: session.terminal) { hosts.insert(host) }
            } else { automationNeedsFreshScreen.remove(member) }
        }
        if allSessions {
            // Release the empty tables too, rather than keeping the capacity
            // allocated by many previous sessions. Delivery receipts stay live.
            screens.removeAll(); screenAnalyses.removeAll(); screenAnalysisCacheBytes = 0
            activityTrackers.removeAll(); screenObservedAt.removeAll()
            remoteStreams.removeAll(); remoteMonitorFrames.removeAll(); observedModels.removeAll(); appliedModels.removeAll()
            remoteObservedScreens.removeAll(); remoteFrames.removeAll()
            remoteScreenReads.removeAll(); remoteInitialReads.removeAll()
            capacityStates.removeAll(); exitRecoveries.removeAll(); exitRecoveryTasks.removeAll()
            exitLaunchReads.values.forEach { $0.cancel() }; exitLaunchReads.removeAll()
            terminalChoiceTasks.removeAll(); systemSafetyTasks.removeAll()
            automaticQuestionReplies.removeAll(); answeredTerminalChoices.removeAll()
            remoteInputUntil.removeAll(); readableQuestionSessions.removeAll()
            unchangedScreenReads.removeAll(); hosts.formUnion(screenConnections.keys)
        }
        for host in hosts {
            unchangedScreenReads[host] = 0
            requestScreenRefresh(host, ids: allSessions ? nil : Set(members))
        }
        let count = allSessions ? sessions.values.filter { $0.phase != .ended }.count : members.count
        let automatic = selected.map { effectiveAutomatic($0.id) } ?? sessions.values.contains { $0.phase != .ended && effectiveAutomatic($0.id) }
        let result = AutomationResetResult(sessionCount: count, cancelledTasks: cancelledTasks,
            awaitingDelivery: awaitingDelivery, automatic: automatic, paused: snapshot.paused, allSessions: allSessions)
        if let selected { sessions[selected.id]?.activityDetail = result.message }
        _ = log(AuditEvent(sessionID: selected?.id ?? "all-sessions", summary: allSessions ? "모든 세션 자동화 초기화·재실행" : "자동화 초기화·재실행", outcome: result.message,
            source: "자동화 복구", context: selected.map { AuditContext(session: $0) }))
        historyPollSignal.notify()
        claudeHookSignals.values.forEach { $0.notify() }
        publish()
        return result
    }

    /// Only an explicit switch action can replace an old binding of unknown origin.
    /// Group jobs and passive window refreshes cannot make this choice.
    public func requestAutomatic(_ id: String, enabled: Bool) async throws {
        guard enabled, let original = sessions[id], projectCodexActivity(original).canReconnectCodexApprovals else {
            return try setAutomatic(id, enabled: enabled)
        }
        let epoch = observationEpoch, revision = automaticPreferenceRevision[id]
        let saved = codexDirectories[id]
        if let saved, saved.retired {
            guard let check = try await recheckReviewedTab(original, saved: saved),
                  epoch == observationEpoch, revision == automaticPreferenceRevision[id], codexDirectories[id] == saved else {
                throw AppError.message("초기화 이후 현재 탭의 대화를 확인하지 못해 기존 연결을 유지했습니다.")
            }
            return try enableRecheckedTab(original, check: check)
        }
        let rows = try await readSessionGroupSessions(selectedIDs: [id], reconcile: false, useStatusCache: false,
                                                       priority: .userInitiated, shareMetadata: false)
        try Task.checkCancellation()
        guard epoch == observationEpoch, revision == automaticPreferenceRevision[id], let row = rows.first,
              let saved, let binding = verifiedApprovalReplacement(original, saved: saved, row: row) else {
            throw AppError.message("현재 탭의 대화를 확인하지 못했습니다. 대화 연결 확인에서 현재 대화를 선택해주세요.")
        }
        try setAutomatic(id, enabled: true, replacement: binding)
    }

    /// Stage the proven identity for the normal approval guards. No suspension,
    /// publication or observer update until the single settings transaction succeeds.
    private func enableRecheckedTab(_ original: AgentSession, check: RecheckedTab) throws {
        let id = original.id, row = check.row
        guard let directory = row.codexDirectory, let current = sessions[id],
              projectCodexActivity(current).canReconnectCodexApprovals else { throw CancellationError() }
        let previous = codexDirectories[id], clears = groupClearOperations, start = groupConversationStarts[id]
        codexDirectories[id] = directory
        groupClearOperations = check.clears
        groupConversationStarts[id] = (row.conversationID, Date())
        do {
            guard let binding = verifiedApprovalReplacement(original, saved: directory, row: row, rechecked: true) else {
                throw AppError.message("현재 탭과 승인 대상이 일치하지 않아 연결을 변경하지 않았습니다.")
            }
            let values = [
                CodexSessionDirectory.key: String(decoding: try JSONEncoder().encode(codexDirectories), as: UTF8.self),
                "sessionGroupClearOperations": String(decoding: try JSONEncoder().encode(check.clears), as: UTF8.self)
            ]
            try setAutomatic(id, enabled: true, replacement: binding, identityValues: values)
        } catch {
            codexDirectories[id] = previous
            groupClearOperations = clears
            groupConversationStarts[id] = start
            throw error
        }
        let name = CodexProfileConversationBinding.terminalName(row.session.terminalTitle, cwd: row.session.cwd)
        rememberTabConversation(row, id: directory.id, home: directory.home, name: name)
        tabConversationRetryAfter.removeValue(forKey: id)
        mailboxIdentityRetryAfter.removeValue(forKey: id)
        groupClearChanges.notify()
        refreshSessionGroupBadges()
    }

    func verifiedApprovalReplacement(_ original: AgentSession, saved: CodexSessionDirectory,
                                     row: SessionGroupLiveSession, rechecked: Bool = false) -> CodexApprovalBinding? {
        let id = original.id
        guard !remoteInputStopped, !automaticInputBusy(id), !codexAccountInputHeld(id),
              let current = sessions[id], current.id == row.id, current.pid == original.pid,
              current.started == original.started, current.tty == original.tty, current.cwd == original.cwd,
              current.terminalTitle == row.session.terminalTitle,
              let old = original.codexApprovalBinding, old.discovered != false,
              current.codexApprovalBinding?.threadID == old.threadID, current.codexApprovalBinding?.discovered == old.discovered,
              store.value("codexApprovalBinding:" + id) != "", rechecked || projectCodexActivity(current).canReconnectCodexApprovals,
              let tab = saved.tab, tab == row.tabShell?.terminalSessionID, !saved.retired,
              saved.matches(current, home: saved.home, tab: tab), row.providerHome == saved.home,
              let evidence = row.codexDirectory, evidence.id == saved.id, evidence.tab == tab,
              evidence == codexDirectories[id], evidence.home == saved.home, !evidence.retired,
              row.conversationID.flatMap(UUID.init(uuidString:)) == saved.id, rechecked || UUID(uuidString: old.threadID) != saved.id,
              canRetainCodexConnection(row, home: saved.home, id: saved.id),
              !sessions.values.contains(where: { other in
                  guard other.id != id, other.phase != .ended, other.agent == .codex else { return false }
                  if let bound = other.codexApprovalBinding, UUID(uuidString: bound.threadID) == saved.id { return true }
                  guard let directory = codexDirectories[other.id], !directory.retired else { return false }
                  return directory.home == saved.home && directory.id == saved.id
              }) else { return nil }
        var candidate = current
        let binding = CodexApprovalBinding(threadID: saved.id.uuidString.lowercased(),
                                           title: current.displayedTerminalTitle, discovered: true)
        candidate.codexApprovalBinding = binding
        guard currentApprovalRoot(candidate) else { return nil }
        return binding
    }

    public func setAutomatic(_ id: String, enabled: Bool) throws {
        try setAutomatic(id, enabled: enabled, replacement: nil)
    }

    private func setAutomatic(_ id: String, enabled: Bool, replacement: CodexApprovalBinding?,
                              identityValues: [String: String] = [:]) throws {
        let target = ownerID(id) ?? id
        guard var session = sessions[target] else { throw AppError.message("이 세션의 승인 연결을 먼저 설정해주세요.") }
        if let replacement {
            guard enabled, target == id else { throw CancellationError() }
            session.codexApprovalBinding = replacement
            guard currentApprovalRoot(session) else { throw CancellationError() }
        } else if enabled {
            guard let row = presentedSessions().first(where: { $0.id == target }), projectCodexActivity(row).canApprove else {
                throw AppError.message("이 세션의 승인 연결을 먼저 설정해주세요.")
            }
        }
        var nextParents = claudeParents
        // Explicit control of an orphan starts a new, independent opt-in.
        if ownerID(id) == nil { nextParents.removeValue(forKey: id) }
        var values = ["automatic:\(target)": enabled ? "true" : "false", "claudeParents": String(decoding: try JSONEncoder().encode(nextParents), as: UTF8.self)]
        if let replacement {
            values["codexApprovalBinding:" + target] = String(decoding: try JSONEncoder().encode(replacement), as: UTF8.self)
        }
        values.merge(identityValues, uniquingKeysWith: { current, _ in current })
        try store.setValues(values)
        claudeParents = nextParents
        automaticPreferenceRevision[target, default: 0] &+= 1
        session.automatic = enabled; sessions[target] = session
        if let replacement {
            transitionCodexConversation(target, to: UUID(uuidString: replacement.threadID), at: Date())
        }
        reconcileCodexStatusObserver()
        if let owned = managedPTY.owned(tty: session.tty) { ptyAutomatic[owned.descriptor.ptyID] = enabled }
        for member in groupIDs(target) { screens[member]?.scheduledID = nil }
        if !enabled {
            for member in groupIDs(target) {
                automationRuntime.cancelScreenApprovals(member)
                clearFencedCodexVerification(member)
                revokeAgyLease(member)
                cancelCodexProgressCheck(member);codexProgressTrackers.removeValue(forKey:member)
                if sessions[member]?.codexProgressRecovery?.phase != .review {sessions[member]?.codexProgressRecovery=nil}
                cancelTerminalChoice(member)
                cancelCapacityResume(member)
                capacityStates.removeValue(forKey: member)
                exitRecoveryTasks[member]?.cancel()
                exitRecoveries[member]?.automaticCancelled = true
            }
            saveExitRecoveries()
        }
        publish()
        if enabled {
            for member in groupIDs(target) {
                scheduleSystemSafety(member); scheduleScreenApproval(member)
                if let current = sessions[member], let host = ScreenHost(kind: current.terminal) {
                    unchangedScreenReads[host] = 0
                    requestScreenRefresh(host, ids: [member])
                }
            }
            historyPollSignal.notify()
            claudeHookSignals.values.forEach { $0.notify() }
        }
        Task { await evaluateKeepAwake() }
    }
    private func invalidateHostIPC() {
        for (host,adapter) in screenAdapters where adapter.usesHostIPC { AutomationIPC.shared.invalidate(host.title) }
    }
    public func setPaused(_ paused: Bool) throws {
        if paused {
            for id in sessions.keys {
                automationRuntime.cancelScreenApprovals(id)
                clearFencedCodexVerification(id)
                revokeAgyLease(id)
            }
            invalidateHostIPC()
            cohortExecutionTasks.values.forEach{$0.cancel()}
            exitRecoveryTasks.values.forEach { $0.cancel() }
        }
        snapshot.paused = paused; revision &+= 1
        reconcileCodexStatusObserver()
        if paused {
            for id in Array(codexProgressJobs.keys) {cancelCodexProgressCheck(id)}
            codexProgressTrackers.removeAll()
            for id in sessions.keys where sessions[id]?.codexProgressRecovery?.phase != .review {sessions[id]?.codexProgressRecovery=nil}
        }
        if paused { for id in Array(terminalChoiceTasks.keys) { cancelTerminalChoice(id) } }
        for id in screens.keys { screens[id]?.scheduledID = nil }
        for id in Array(capacityStates.keys) { capacityStates[id]?.scheduledID = nil }
        try store.set("paused", paused ? "true" : "false")
        if !paused {
            for id in screens.keys { scheduleScreenApproval(id) }
            for id in systemSafetyStates.keys { scheduleSystemSafety(id) }
            // A deadline that passed while paused still leaves a moment to cancel.
            for (id, state) in capacityStates where state.phase == .waiting {
                capacityStates[id]?.deadline = max(state.deadline, Date().addingTimeInterval(5))
                scheduleCapacityResume(id)
            }
        }
        publish()
        if !paused {
            for host in ScreenHost.allCases { unchangedScreenReads[host] = 0 }
            for host in ScreenHost.allCases { requestScreenRefresh(host) }
            historyPollSignal.notify()
        }
        claudeHookSignals.values.forEach { $0.notify() }
        Task { await evaluateKeepAwake() }
    }
    public func connectTerminal() async { await connectScreenHost(.terminal) }
    public func disconnectTerminal() { disconnectScreenHost(.terminal) }
    public func refreshTerminal() async { await refreshScreenHost(.terminal) }
    /// Hosts poll independently; a slow Orca CLI must not delay Terminal or iTerm2.
    public func refreshScreens() async {
        async let terminal: Void = refreshScreenHost(.terminal)
        async let iterm: Void = refreshScreenHost(.iterm)
        async let orca: Void = refreshScreenHost(.orca)
        async let tmux: Void = refreshScreenHost(.tmux)
        async let pty: Void = refreshScreenHost(.pty)
        _ = await (terminal, iterm, orca, tmux, pty)
    }
    public func connectScreenHost(_ host: ScreenHost) async {
        do { try store.set(Self.enabledKey(host), "true") }
        catch { updateHealth(host) { $0.status = "연결 설정 저장 실패: \(error.localizedDescription)" }; return }
        let connectID = UUID()
        screenConnections[host,default:ScreenConnection()].connectID = connectID
        screenConnections[host]?.enabled = true
        updateSessionMonitoringActivity()
        screenConnections[host]?.admissionMisses = 0
        screenConnections[host]?.batchSize = RemoteTerminalPolling.BatchSize()
        if screenAdapters[host]?.usesHostIPC == true {
            do {
                if try await !HostAutomationPermission.check(host) {
                    guard screenConnections[host]?.connectID == connectID, !remoteInputStopped else { return }
                    try await Task.detached { try HostAutomationPermission.request(host) }.value
                }
            } catch {
                guard screenConnections[host]?.connectID == connectID, !remoteInputStopped else { return }
                let denied = error is TerminalAdapterError
                let now = ProcessInfo.processInfo.systemUptime
                let confirmed = !denied && snapshot.health.screen(host).connected && sessions.values.contains {
                    $0.terminal == host.kind && $0.phase != .ended && screenReadSucceeded.contains($0.id) &&
                        lastConfirmedScreenRead[$0.id].map { now - $0 < 20 } == true
                }
                screenConnections[host]?.permissionBlocked = denied
                screenConnections[host]?.retryAfter = Date().addingTimeInterval(5)
                if denied {
                    for id in Array(sessions.keys) where sessions[id]?.agent == .agy && sessions[id]?.terminal == host.kind && sessions[id]?.phase != .ended {
                        automationNeedsFreshScreen.insert(id)
                        automationRuntime.cancelScreenApprovals(id)
                        revokeAgyLease(id)
                        if sessions[id]?.channel == .hook {
                            clearScreen(id, keepRemote: false)
                            if let hookEvent = agyEvents[id], var current = sessions[id], current.phase == .approval {
                                applyAgyState(hookEvent, to: &current, forcePhase: true)
                                sessions[id] = current
                            }
                        } else {
                            sessions[id]?.channel = .none
                            sessions[id]?.setPhase(.unknown, detail: "\(host.title) 연결이 끊겨 현재 상태를 확인할 수 없습니다.")
                            clearScreen(id, keepRemote: false)
                        }
                    }
                }
                requestScreenRefresh(host)
                updateHealth(host) {
                    $0.requested = true; $0.connected = confirmed; $0.connecting = false
                    $0.status = confirmed ? "터미널 권한 조회 지연 · 자동 재확인 중" : error.localizedDescription
                }
                return
            }
            guard screenConnections[host]?.connectID == connectID, !remoteInputStopped else { return }
        }
        unchangedScreenReads[host] = 0
        screenConnections[host]?.permissionBlocked = false; screenConnections[host]?.retryAfter = .distantPast
        updateHealth(host) { $0.requested = true; $0.status = "연결 확인 중…" }
        await refreshScreenHost(host, reportConnecting: true); publish()
        requestScreenRefresh(host)
    }
    public func disconnectScreenHost(_ host: ScreenHost) {
        for id in sessions.keys where sessions[id]?.channel == host.channel || (sessions[id]?.agent == .agy && sessions[id]?.terminal == host.kind) {
            automationRuntime.cancelScreenApprovals(id)
            if sessions[id]?.agent == .agy { revokeAgyLease(id) }
        }
        if screenAdapters[host]?.usesHostIPC == true { AutomationIPC.shared.invalidate(host.title) }
        screenConnections[host]?.connectID = nil
        screenConnections[host]?.enabled = false; revision &+= 1
        updateSessionMonitoringActivity()
        requestedScreenRefresh.removeValue(forKey: host)
        screenPollSignals[host]?.notify()
        unchangedScreenReads[host] = 0
        if host == .tmux { tmuxRelay.stop() }
        for id in sessions.keys where sessions[id]?.terminal == host.kind {
            screenReadSucceeded.remove(id)
            approvalScreenRequestedAt.removeValue(forKey: id)
            lastConfirmedScreenRead.removeValue(forKey: id)
            profileConversations.removeValue(forKey: id)
            profileConversationQueries.removeValue(forKey: id)
            cancelRemoteInitialRead(id)
            remoteScreenReads.removeValue(forKey: id)?.task.cancel(); remoteFrames.removeValue(forKey: id)
            textObservationFlights.removeValue(forKey: id); textObservationFrames.removeValue(forKey: id)
            remoteMonitorFrames.removeValue(forKey: id)
            observedModels.removeValue(forKey: id)
            appliedModels.removeValue(forKey: id)
        }
        updateHealth(host) { $0.status = "연결 해제됨"; $0.requested = false; $0.connected = false; $0.connecting = false }
        do { try store.set(Self.enabledKey(host), "false") }
        catch { updateHealth(host) { $0.status = "연결은 해제했지만 설정을 저장하지 못했습니다: \(error.localizedDescription)" } }
        for id in Array(sessions.keys) where sessions[id]?.channel == host.channel {
            sessions[id]?.channel = .none; sessions[id]?.setPhase(.unknown, detail: "\(host.title) 연결이 해제되어 현재 상태를 확인할 수 없습니다."); clearScreen(id, keepRemote: false)
            capacityStates.removeValue(forKey: id)
        }
        for id in Array(sessions.keys) where sessions[id]?.agent == .agy && sessions[id]?.channel == .hook && sessions[id]?.terminal == host.kind {
            clearScreen(id, keepRemote: false)
            sessions[id]?.pendingSummary = nil
            sessions[id]?.pendingRequestID = nil
            sessions[id]?.pendingInTerminal = false
            sessions[id]?.systemCommandRisk = nil
            if let hookEvent = agyEvents[id], var current = sessions[id], current.phase == .approval {
                applyAgyState(hookEvent, to: &current, forcePhase: true)
                sessions[id] = current
            }
        }
        publish()
    }
    public func refreshScreenHost(_ host: ScreenHost, reportConnecting: Bool = false) async {
        _ = await refreshScreenHost(host, reportConnecting:reportConnecting, targets:nil)
    }

    @discardableResult
    private func refreshScreenHost(_ host: ScreenHost, reportConnecting: Bool, targets suppliedTargets: [AgentSession]?,
                                   hostTargets: [AgentSession]? = nil, selectedOnly: Bool = false, monitoring: Bool = false,
                                   progress: MonitorReadProgress = MonitorReadProgress()) async -> Bool? {
        let epoch = observationEpoch, connectionID = screenConnections[host]?.connectID
        while !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch,
              let connection = screenConnections[host], connection.enabled, connection.connectID == connectionID,
              !connection.permissionBlocked, (Date() >= connection.retryAfter || (!monitoring && connection.admissionMisses > 0)),
              let adapter = screenAdapters[host] {
            let targets = suppliedTargets?.compactMap { original -> AgentSession? in
                guard let live = sessions[original.id], live.phase != .ended, live.terminal == host.kind,
                      live.tty == original.tty, live.screenHandle == original.screenHandle else { return nil }
                return live
            } ?? pollingTargets(host)
            if suppliedTargets?.isEmpty == false && targets.isEmpty { return nil }
            let requests = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, ScreenTarget(tty: $0.tty, handle: $0.screenHandle)) })
            let epochs = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, automationRuntime.epoch($0.id)) })
            if let active = hostScreenReads[host] {
                let covered = active.connectionID == connectionID && active.selectedOnly == selectedOnly &&
                    !targets.contains { (codexStatusObserver.reads.requiredAfter($0.id) ?? 0) > active.started } &&
                    requests.allSatisfy { active.targets[$0.key] == $0.value && active.epochs[$0.key] == epochs[$0.key] } &&
                    (!targets.isEmpty || active.targets.isEmpty)
                let result = await active.task.value
                if covered && !active.task.isCancelled && !(active.monitoring && !monitoring && result == nil) { return result }
                continue
            }
            let task = Task {
                defer { if observationEpoch == epoch { hostScreenReads[host] = nil } }
                return await performScreenRead(host, connection: connection, adapter: adapter, epoch: epoch,
                                               targets: targets, hostTargets: hostTargets, selectedOnly: selectedOnly,
                                               reportConnecting: reportConnecting, monitoring: monitoring, progress: progress)
            }
            hostScreenReads[host] = HostScreenRead(connectionID: connectionID, selectedOnly: selectedOnly, monitoring: monitoring,
                                                  targets: requests, epochs: epochs, task: task)
            return await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        }
        return nil
    }

    private func markMonitorReadDelayed(_ id: String, host: ScreenHost, now: TimeInterval) {
        let isHookAgy = sessions[id]?.agent == .agy && sessions[id]?.channel == .hook && sessions[id]?.terminal == host.kind
        guard sessions[id]?.channel == host.channel || isHookAgy else { return }
        let observed = screenObservedAt[id]
        let ipcDelay = screenAdapters[host]?.usesHostIPC == true
        if ipcDelay { screenConnections[host]?.lastIPCReadDelay = Date() }
        if isHookAgy {
            automationNeedsFreshScreen.insert(id)
            automationRuntime.cancelScreenApprovals(id)
            revokeAgyLease(id)
            clearScreen(id, keepRemote: true, preserveSummary: true)
            if ipcDelay { screenObservedAt[id] = observed }
            return
        }
        let firstMiss = automationNeedsFreshScreen.insert(id).inserted && screenReadSucceeded.contains(id)
        let recent = screenReadSucceeded.contains(id) && lastConfirmedScreenRead[id].map { now - $0 < 20 } == true
        if !firstMiss && !recent {
            sessions[id]?.channel = .none
            screenReadSucceeded.remove(id)
        }
        clearScreen(id, keepRemote: true, preserveSummary: true)
        // Retain only the observation time for discovery. The old approval frame is invalid.
        if ipcDelay { screenObservedAt[id] = observed }
    }

    private func performScreenRead(_ host: ScreenHost, connection: ScreenConnection, adapter: ScreenHostAdapter,
                                   epoch: UInt64, targets: [AgentSession], hostTargets: [AgentSession]?,
                                   selectedOnly: Bool, reportConnecting: Bool, monitoring: Bool, progress: MonitorReadProgress) async -> Bool? {
        guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch,
              screenConnections[host]?.enabled == true, screenConnections[host]?.connectID == connection.connectID else { return nil }
        let automationEpochs = automationRuntime.epochs
        let automationDefaultEpoch = automationRuntime.defaultEpoch
        let announceConnection = reportConnecting || !snapshot.health.screen(host).connected
        if announceConnection { updateHealth(host) { $0.connecting = true } }
        defer {
            if announceConnection, observationEpoch == epoch, screenConnections[host]?.connectID == connection.connectID {
                updateHealth(host) { $0.connecting = false }
            }
        }
        let title = host.title
        if !targets.isEmpty { nativeKeyboardActivity.prepare(host.kind) }
        let readStartedAt = Date()
        do {
            let readStartedUptime = ProcessInfo.processInfo.systemUptime
            var requiredAfter: [String: TimeInterval] = [:]
            if host == .terminal {
                for target in targets where target.agent == .codex {
                    requiredAfter[target.id] = codexStatusObserver.reads.requiredAfter(target.id)
                }
            }
            var sharedScreens: [String: TerminalScreen] = [:]
            var sharedDates: [String: Date] = [:]
            let sharedPermission: Bool
            let hasRecentViewerFrame = targets.contains { target in
                guard requiredAfter[target.id] == nil, let frame = remoteFrames[target.id], !userInputHasPriority(target.id) else { return false }
                return (0..<0.18).contains(readStartedAt.timeIntervalSince(frame.frame.observedAt))
            }
            if host == .terminal, hasRecentViewerFrame, let target = targets.first, let capture = nativeWindowCapture(for: target) {
                sharedPermission = try await capture.checkAutomationPermission()
            } else { sharedPermission = false }
            if host == .terminal, sharedPermission {
                for target in targets where requiredAfter[target.id] == nil && !userInputHasPriority(target.id) {
                    guard let frame = remoteFrames[target.id],
                          frame.generation == remoteGeneration(target, host: host),
                          let read = remoteScreenReads[target.id], !read.task.isCancelled,
                          read.target == ScreenTarget(tty: target.tty, handle: target.screenHandle),
                          read.generation == frame.generation, read.observedAt == frame.frame.observedAt,
                          read.sourceRevision == remoteTerminalChanges[target.id]?.revision,
                          (0..<0.18).contains(Date().timeIntervalSince(frame.frame.observedAt)) else { continue }
                    guard let observed = try? await read.task.value,
                          observed.generation == frame.generation,
                          observed.observedAt == frame.frame.observedAt,
                          ScreenTextEquality.identical(observed.raw, frame.raw),
                          (0..<0.18).contains(Date().timeIntervalSince(observed.observedAt)) else { continue }
                    sharedScreens[target.tty] = TerminalScreen(tty: target.tty, contents: observed.raw,
                        appearance: observed.appearance?.validated(for: observed.raw),
                        cursor: observed.cursor?.validated(for: observed.raw), display: observed.display?.validated())
                    sharedDates[target.id] = observed.observedAt
                }
            }
            let requests = targets.filter { sharedDates[$0.id] == nil }
            let viewerDates = sharedDates
            let waitForSlot = !monitoring || connection.admissionMisses >= 2
            let observationStarted = ProcessInfo.processInfo.systemUptime
            let observation = try await observeTerminalText(requests, host: host, adapter: adapter, source: .monitor,
                                                            waitForSlot: waitForSlot, monitor: progress, requiredAfter: requiredAfter)
            let observationElapsed = ProcessInfo.processInfo.systemUptime - observationStarted
            for id in observation.reused { sharedDates[id] = observation.dates[id] }
            let reusedScreens = sharedScreens, reusedDates = sharedDates
            var cached: [String: (analysis: ScreenAnalysis?, raw: String, observedAt: Date?)] = [:]
            cached.reserveCapacity(targets.count)
            for target in targets {
                if let previous = remoteObservedScreens[target.id] {
                    cached[target.id] = (screenAnalyses[target.id].flatMap { ScreenTextEquality.identical($0.raw, previous.raw) ? $0.analysis : nil }, previous.raw, previous.observedAt)
                } else if let previous = remoteMonitorFrames[target.id] {
                    cached[target.id] = (nil, previous.raw, nil)
                }
            }
            let analysisTargets = targets.map { (id: $0.id, tty: $0.tty, agent: $0.agent) }
            let worker = Task.detached(priority: .userInitiated) {
                let (result, deferred) = (observation.snapshot, observation.deferred)
                var screensByTTY = reusedScreens
                screensByTTY.reserveCapacity(result.screens.count)
                for screen in result.screens where screensByTTY[screen.tty] == nil {
                    screensByTTY[screen.tty] = screen
                }
                var analyses: [String: ScreenAnalysis] = [:]
                var sharedAnalyses: [ScreenAnalysisStorageKey: (raw: String, analysis: ScreenAnalysis)] = [:]
                var changedIDs = Set<String>()
                var unchangedObservedAt: [String: Date] = [:]
                for target in analysisTargets {
                    try Task.checkCancellation()
                    guard let screen = screensByTTY[target.tty] else { continue }
                    if let previous = cached[target.id],
                       previous.analysis?.agent == nil || previous.analysis?.agent == target.agent,
                       ScreenTextEquality.identical(previous.raw, screen.contents) {
                        analyses[target.id] = previous.analysis ?? ScreenAnalysis(raw: screen.contents, agent: target.agent)
                        if let observedAt = previous.observedAt { unchangedObservedAt[target.id] = observedAt }
                    } else {
                        changedIDs.insert(target.id)
                        var storageKey: ScreenAnalysisStorageKey?
                        _ = screen.contents.utf8.withContiguousStorageIfAvailable { bytes in
                            if let address = bytes.baseAddress {
                                storageKey = ScreenAnalysisStorageKey(address: UInt(bitPattern: address),
                                    byteCount: bytes.count, agent: target.agent.rawValue)
                            }
                        }
                        if let storageKey, let shared = sharedAnalyses[storageKey],
                           ScreenTextEquality.identical(shared.raw, screen.contents) {
                            analyses[target.id] = shared.analysis
                        } else {
                            let analysis = ScreenAnalysis(raw: screen.contents, agent: target.agent)
                            analyses[target.id] = analysis
                            if let storageKey { sharedAnalyses[storageKey] = (screen.contents, analysis) }
                        }
                    }
                }
                return (result.failures, screensByTTY, analyses, changedIDs, unchangedObservedAt, deferred)
            }
            let (failures, screensByTTY, analyses, changedIDs, unchangedObservedAt, deferred) = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch, screenConnections[host]?.enabled == true,
                  screenConnections[host]?.connectID == connection.connectID else { return nil }
            let hadTargets = !targets.isEmpty
            let targets = targets.filter { target in
                // A signal received during this pass has already queued
                // another refresh. Do not publish its predecessor as current.
                if host == .terminal, let after = codexStatusObserver.reads.requiredAfter(target.id),
                   after > readStartedUptime { return false }
                guard !observation.invalidated.contains(target.id), (automationEpochs[target.id] ?? automationDefaultEpoch) == automationRuntime.epoch(target.id),
                      let current = sessions[target.id], current.phase != .ended,
                      current.pid == target.pid, current.started == target.started,
                      current.tty == target.tty, current.terminal == host.kind, current.screenHandle == target.screenHandle else { return false }
                if let latest = remoteObservedScreens[target.id]?.observedAt, latest > (reusedDates[target.id] ?? observation.dates[target.id] ?? readStartedAt) { return false }
                if let at = viewerDates[target.id] {
                    guard !userInputHasPriority(target.id),
                          remoteFrames[target.id]?.frame.observedAt == at,
                          remoteFrames[target.id]?.generation == remoteGeneration(current, host: host),
                          remoteScreenReads[target.id]?.sourceRevision == remoteTerminalChanges[target.id]?.revision,
                          (0..<0.18).contains(Date().timeIntervalSince(at)) else { return false }
                }
                if host == .pty {
                    guard let id = ptySessionBindings[target.id], (try? managedPTY.terminal(id).isRunning) == true else { return false }
                }
                return true
            }
            if adapter.usesHostIPC {
                let remaining = AutomationIPC.shared.cooldownRemaining(host.title)
                if remaining > 0 { screenConnections[host]?.retryAfter = Date().addingTimeInterval(remaining) }
            }
            if hadTargets && targets.isEmpty { return nil }
            screenConnections[host]?.admissionMisses = 0
            if hostTargets != nil, adapter.usesHostIPC {
                if deferred.isEmpty {
                    // CPU work parsing long screens does not occupy the host channel.
                    screenConnections[host]?.batchSize.completed(count: requests.count, elapsed: observationElapsed,
                        backgroundTerminal: host == .terminal && adapter.terminalIsInBackground())
                } else {
                    screenConnections[host]?.batchSize.timedOut(count: requests.count)
                }
            }
            let unchanged = !targets.isEmpty && targets.allSatisfy { screensByTTY[$0.tty] != nil && !changedIDs.contains($0.id) }
            let hasLiveViewer = targets.contains { remoteTerminalChanges[$0.id]?.hasObservers == true }
            unchangedScreenReads[host] = unchanged && !hasLiveViewer
                ? min(unchangedScreenReads[host, default: 0] + 1, 16) : 0
            for target in targets {
                if deferred.contains(target.tty) {
                    progress.deferredIDs.insert(target.id)
                    unchangedSessionReads[target.id] = 0
                    continue
                }
                screenReadAt[target.id] = readStartedUptime
                let read = screensByTTY[target.tty] != nil
                if read {
                    screenReadSucceeded.insert(target.id)
                    lastConfirmedScreenRead[target.id] = readStartedUptime
                    if host == .terminal, target.agent == .codex {
                        let timing = progress.timing(target.tty)
                        codexStatusObserver.reads.confirm(target.id, selected: progress.selected, started: readStartedUptime,
                            admitted: timing.admitted, received: timing.received, finished: ProcessInfo.processInfo.systemUptime)
                    }
                } else {
                    screenReadSucceeded.remove(target.id)
                    lastConfirmedScreenRead.removeValue(forKey:target.id)
                }
                let stable = read && !changedIDs.contains(target.id) && remoteTerminalChanges[target.id]?.hasObservers != true
                unchangedSessionReads[target.id] = stable ? min((unchangedSessionReads[target.id] ?? 0) + 1, 16) : 0
            }
            let readIDs = Set(targets.map(\.id))
            let earlier = (hostTargets ?? []).filter { !readIDs.contains($0.id) }
            let connected = targets.reduce(into: 0) { if screensByTTY[$1.tty] != nil { $0 += 1 } }
                + earlier.reduce(into: 0) { if screenReadSucceeded.contains($1.id) { $0 += 1 } }
            let missing = targets.count + earlier.count - connected
            updateHealth(host) { health in
                health.connected = connected > 0 || targets.isEmpty
                if connected > 0 {
                    health.status = "연결됨 · \(connected)개 세션" + (missing > 0 ? " · \(missing)개 탭 확인 필요" : "")
                } else if targets.isEmpty {
                    health.status = "연결됨 · \(title)에서 실행 중인 CLI 세션 없음"
                } else {
                    health.status = "해당 세션의 \(title) 탭을 읽지 못했습니다. " + (failures.first?.message ?? "닫힌 탭인지 확인한 후 다시 연결해주세요.")
                }
            }
            let ttyOwners = Dictionary(grouping: hostTargets ?? pollingTargets(host), by: \.tty)
            withScreenPublicationBatch {
                var sessionProjectionChanged = false
                for target in targets {
                    if deferred.contains(target.tty) {
                        markMonitorReadDelayed(target.id, host: host, now: ProcessInfo.processInfo.systemUptime)
                        sessionProjectionChanged = true
                        continue
                    }
                    guard let screen = screensByTTY[target.tty] else {
                        if sessions[target.id]?.channel != .hook {
                            let detail = "이 세션의 \(title) 탭을 읽지 못했습니다. " + (failures.first(where: { $0.tty == target.tty })?.message ?? "탭이 열려 있는지 확인해주세요.")
                            let phaseDetail = "현재 \(title) 화면을 읽지 못했습니다."
                            if sessions[target.id].map({ $0.channel != .none }) == true || sessions[target.id]?.phase != .unknown ||
                                sessions[target.id]?.pendingSummary != nil || sessions[target.id]?.pendingInTerminal == true ||
                                sessions[target.id]?.pendingRequestID != nil || sessions[target.id]?.systemCommandRisk != nil ||
                                sessions[target.id]?.detail != detail || sessions[target.id]?.activityDetail != phaseDetail {
                                sessions[target.id]?.channel = .none
                                sessions[target.id]?.setPhase(.unknown, detail: phaseDetail)
                                sessions[target.id]?.pendingSummary = nil
                                sessions[target.id]?.detail = detail
                                sessionProjectionChanged = true
                            }
                            let needsClear = screens[target.id] != nil || activityTrackers[target.id] != nil ||
                                screenObservedAt[target.id] != nil || screenAnalyses[target.id] != nil || remoteMonitorFrames[target.id] != nil ||
                                sessions[target.id]?.pendingInTerminal == true || sessions[target.id]?.pendingRequestID != nil ||
                                sessions[target.id]?.systemCommandRisk != nil
                            if needsClear { clearScreen(target.id, keepRemote: true) }
                        } else if sessions[target.id]?.agent == .agy {
                            revokeAgyLease(target.id)
                            if screens[target.id] != nil || sessions[target.id]?.phase == .approval ||
                                sessions[target.id]?.pendingSummary != nil || sessions[target.id]?.pendingRequestID != nil ||
                                sessions[target.id]?.pendingInTerminal == true || sessions[target.id]?.systemCommandRisk != nil {
                                clearScreen(target.id, keepRemote: true)
                                if let hookEvent = agyEvents[target.id], var current = sessions[target.id], current.phase == .approval {
                                    applyAgyState(hookEvent, to: &current, forcePhase: true)
                                    sessions[target.id] = current
                                }
                                sessionProjectionChanged = true
                            }
                        }
                        continue
                    }
                    if ttyOwners[target.tty]?.count == 1 {
                        let previous = remoteMonitorFrames[target.id]
                        let same = previous.flatMap { ScreenTextEquality.identical($0.raw, screen.contents) ? $0.observedAt : nil }
                        recordScreenModel(screen.contents, session: target, host: host, at: reusedDates[target.id] ?? observation.dates[target.id] ?? readStartedAt, identicalTo: same)
                    }
                    // A monitor read started before a verified rename must not undo it.
                    if let title = screen.title, sessions[target.id]?.terminalTitle == target.terminalTitle,
                       target.terminalTitle != title {
                        sessions[target.id]?.terminalTitle = title
                        sessionProjectionChanged = true
                    }
                    if reusedDates[target.id] != nil { RemoteTerminalPerformance.shared.increment(.sharedMonitorScreens) }
                    if [.terminal, .iterm].contains(host), viewerDates[target.id] == nil {
                        remoteMonitorFrames[target.id] = RemoteObservedScreen(raw: screen.contents,
                            generation: remoteGeneration(target, host: host), observedAt: reusedDates[target.id] ?? observation.dates[target.id] ?? readStartedAt,
                            appearance: screen.appearance?.validated(for: screen.contents), cursor: screen.cursor?.validated(for: screen.contents), display: screen.display?.validated())
                    }
                    if sessions[target.id]?.channel != .hook || sessions[target.id]?.pendingInTerminal == true {
                        if sessions[target.id]?.channel != .hook, sessions[target.id]?.channel != host.channel {
                            sessions[target.id]?.channel = host.channel
                            sessionProjectionChanged = true
                        }
                        let detail = "화면의 실행 권한 확인을 감지합니다. 일반 질문은 직접 답해주세요."
                        if sessions[target.id]?.detail != detail {
                            sessions[target.id]?.detail = detail
                            sessionProjectionChanged = true
                        }
                        let contentsUnchanged = unchangedObservedAt[target.id].map { $0 == remoteObservedScreens[target.id]?.observedAt } ?? false
                        receiveScreen(sessionID: target.id, raw: screen.contents, generation: approvalGeneration(target.id, host), source: host.channel, at: reusedDates[target.id] ?? observation.dates[target.id] ?? readStartedAt, appearance: screen.appearance, cursor: screen.cursor, display: screen.display, precomputed: analyses[target.id], screenContentsUnchanged: contentsUnchanged)
                    } else if sessions[target.id]?.agent == .agy {
                        let contentsUnchanged = unchangedObservedAt[target.id].map { $0 == remoteObservedScreens[target.id]?.observedAt } ?? false
                        receiveScreen(sessionID: target.id, raw: screen.contents, generation: approvalGeneration(target.id, host), source: host.channel, at: reusedDates[target.id] ?? observation.dates[target.id] ?? readStartedAt, appearance: screen.appearance, cursor: screen.cursor, display: screen.display, precomputed: analyses[target.id], screenContentsUnchanged: contentsUnchanged)
                    }
                }
                if sessionProjectionChanged { publish() }
            }
            return unchanged
        } catch {
            guard !Task.isCancelled, !remoteInputStopped, observationEpoch == epoch else { return nil }
            guard screenConnections[host]?.enabled == true, screenConnections[host]?.connectID == connection.connectID else { return nil }
            let reason = (error as? AutomationIPC.ReadNotStarted)?.reason ?? (error as? AutomationIPC.Failure)
            if error is AutomationIPC.ReadNotStarted || reason == .open || reason == .busy {
                if adapter.usesHostIPC, reason == .busy || reason == .open || reason == .timeout {
                    screenConnections[host]?.lastIPCReadDelay = Date()
                }
                screenConnections[host]?.admissionMisses = reason == .busy ? min(connection.admissionMisses + 1, 2) : 0
                screenConnections[host]?.retryAfter = Date().addingTimeInterval(AutomationIPC.shared.readRetryDelay(host.title))
                for target in targets where sessions[target.id]?.agent == .agy && sessions[target.id]?.channel == .hook && sessions[target.id]?.terminal == host.kind && sessions[target.id]?.phase != .ended {
                    automationNeedsFreshScreen.insert(target.id)
                    automationRuntime.cancelScreenApprovals(target.id)
                    revokeAgyLease(target.id)
                    clearScreen(target.id, keepRemote: true, preserveSummary: true)
                }
                return nil
            }
            if TerminalAppleEvents.isTransientReadFailure(error) {
                let now = ProcessInfo.processInfo.systemUptime
                func recentlyConfirmed(_ id: String) -> Bool {
                    screenReadSucceeded.contains(id) && lastConfirmedScreenRead[id].map { now - $0 < 20 } == true
                }
                let relevant = targets.filter { target in
                    guard let live = sessions[target.id], live.pid == target.pid, live.started == target.started,
                          live.tty == target.tty, live.terminal == host.kind, live.phase != .ended,
                          (automationEpochs[target.id] ?? automationDefaultEpoch) == automationRuntime.epoch(target.id) else { return false }
                    if let latest = remoteObservedScreens[target.id]?.observedAt, latest > readStartedAt { return false }
                    return true
                }
                if hostTargets != nil, adapter.usesHostIPC { screenConnections[host]?.batchSize.timedOut(count: targets.count) }
                // Pace the failed TTYs via screenReadAt below. Only the IPC
                // circuit breaker can suspend other Terminal tabs in rotation.
                let partial = host == .terminal && monitoring && (hostTargets?.count ?? 0) > targets.count
                let cooldown = adapter.usesHostIPC ? AutomationIPC.shared.cooldownRemaining(host.title) : 0
                let retryDelay = partial ? cooldown : max(1, cooldown)
                if retryDelay > 0 {
                    screenConnections[host]?.retryAfter = max(connection.retryAfter, Date().addingTimeInterval(retryDelay))
                }
                if !targets.isEmpty, relevant.isEmpty { return nil }
                // After a scheduling gap, allow one fresh read of the same verified
                // process before dropping its channel. Old frames cannot drive input.
                let firstMiss = Set(relevant.compactMap { target -> String? in
                    guard sessions[target.id]?.channel == host.channel, screenReadSucceeded.contains(target.id),
                          !automationNeedsFreshScreen.contains(target.id) else { return nil }
                    return target.id
                })
                let stillConnected = snapshot.health.screen(host).connected &&
                    (!firstMiss.isEmpty || (hostTargets ?? pollingTargets(host)).contains { recentlyConfirmed($0.id) })
                updateHealth(host) {
                    $0.connected = stillConnected
                    $0.status = stillConnected ? "화면 조회 지연 · 자동 재확인 중" : "화면 응답 대기 · 자동 재연결 중"
                }
                for target in relevant {
                    screenReadAt[target.id] = now
                    markMonitorReadDelayed(target.id, host: host, now: now)
                }
                // The monitor already retries on its own cadence. Repeatedly
                // marking a slow tab urgent can starve other due tabs.
                if !monitoring, !relevant.isEmpty { requestScreenRefresh(host, ids:Set(relevant.map(\.id))) }
                publish()
                return false
            }
            let blocked = error is TerminalAdapterError
            screenConnections[host]?.permissionBlocked = blocked
            screenConnections[host]?.retryAfter = Date().addingTimeInterval(5)
            updateHealth(host) { $0.connected = false; $0.status = error.localizedDescription + (blocked ? "" : " · 자동 재연결 대기") }
            // A host failure clears more channels than just the failed batch.
            // Count each affected tab again only when its own screen returns.
            let affected = Set((selectedOnly && !blocked ? targets : pollingTargets(host)).map(\.id))
            for id in affected {
                screenReadSucceeded.remove(id)
                lastConfirmedScreenRead.removeValue(forKey: id)
                unchangedSessionReads[id] = 0
                guard sessions[id]?.channel == host.channel, sessions[id]?.phase != .ended else { continue }
                let contention = error is AutomationIPC.Failure
                sessions[id]?.channel = .none
                if !contention { sessions[id]?.setPhase(.unknown,detail:"\(title) 연결이 끊겨 현재 상태를 확인할 수 없습니다.") }
                clearScreen(id,keepRemote:!blocked && !contention,preserveSummary:contention)
            }
            for id in affected where sessions[id]?.agent == .agy && sessions[id]?.terminal == host.kind && sessions[id]?.phase != .ended {
                let contention = error is AutomationIPC.Failure
                automationNeedsFreshScreen.insert(id)
                automationRuntime.cancelScreenApprovals(id)
                revokeAgyLease(id)
                if sessions[id]?.channel == .hook {
                    clearScreen(id, keepRemote: !blocked && !contention, preserveSummary: contention)
                    if !contention, let hookEvent = agyEvents[id], var current = sessions[id], current.phase == .approval {
                        applyAgyState(hookEvent, to: &current, forcePhase: true)
                        sessions[id] = current
                    }
                } else if blocked {
                    sessions[id]?.channel = .none
                    sessions[id]?.setPhase(.unknown, detail: "\(title) 연결이 끊겨 현재 상태를 확인할 수 없습니다.")
                    clearScreen(id, keepRemote: false)
                }
            }
            publish()
            unchangedScreenReads[host] = 0
            requestScreenRefresh(host, ids: affected)
            return nil
        }
    }

    public func reveal(_ session: AgentSession) async throws -> TerminalWindowBounds? {
        let live = try await Task.detached { try ProcessDiscovery.read(pid: session.pid) }.value
        guard let current = sessions[session.id], current.canReveal, current.pid == session.pid,
              current.started == session.started, current.tty == session.tty,
              live.contains(where: { $0.pid == session.pid && $0.started == session.started && $0.agent == session.agent
                  && "/dev/" + $0.tty == session.tty }) else {
            throw AppError.message("이 세션이 종료되었거나 터미널이 바뀌었습니다. 목록을 새로고침해주세요.")
        }
        if let host = ScreenHost(kind: current.terminal), let adapter = screenAdapters[host] {
            let target = ScreenTarget(tty: current.tty, handle: current.screenHandle), reveal = adapter.reveal
            return try await Task.detached { try reveal(target) }.value
        } else if let peerID = current.bridgeID, let terminalID = current.terminalID, let peer = peers[peerID] {
            guard peer.send(["method": "reveal", "terminalID": terminalID, "id": UUID().uuidString, "label": session.project, "detail": "\(session.agent.title) · \(session.tty)"]) else { throw AppError.message("VS Code 연결이 끊겼습니다.") }
            return nil
        } else { throw AppError.message("연결 설정에서 해당 터미널을 먼저 연결해주세요.") }
    }

    public func installClaude(executable: String) throws {
        _ = try HookInstaller.install(executable: executable, home: paths.directory.path)
        monitoring.set(.hookListener, active: true)
        snapshot.health.claude = "설치됨 · 다음 세션 이벤트 대기"
    }
    public func upgradeClaudeHooks(executable: String, settingsURL:URL = HookInstaller.settingsURL) {
        // A duplicate/failed launch must not replace the active app's helper.
        guard server != nil else{return}
        do { try HookInstaller.upgradeTimeouts(executable: executable,home:paths.directory.path,url:settingsURL) }
        catch { snapshot.health.claude = "훅 응답 대기 설정을 갱신하지 못했습니다. 연결 설정에서 Claude 훅을 다시 설치해주세요." }
    }
    public func removeClaude(settingsURL: URL = HookInstaller.settingsURL) throws {
        let targets = sessions.values.filter { $0.channel == .hook }.map(\.id)
        // Disconnecting also turns these sessions off. Persist that decision before
        // removing the hooks so a restart cannot revive an old enabled preference.
        for id in targets { try setAutomatic(id, enabled: false) }
        for pending in Array(liveClaudeHooks.values) where pending.receipt.response == nil {
            try releaseClaudeApproval(sessionID: pending.request.sessionID, requestID: pending.request.id)
        }
        _ = try HookInstaller.install(executable: nil, url: settingsURL)
        monitoring.set(.hookListener, active: false)
        snapshot.health.claude = "훅 연결 해제됨"
        for id in targets {
            sessions[id]?.channel = .none; sessions[id]?.automatic = false
            sessions[id]?.setPhase(.unknown, detail: "Claude 훅 연결이 해제되었습니다.")
        }
        publish()
    }

    public func auditHistory(search: String = "", result: AuditResult? = nil, through: Date = Date(), offset: Int = 0,
                             before: AuditCursor? = nil, countTotal: Bool = true) async throws -> AuditPage {
        let path = paths.database
        let reader = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try AuditStore(path: path, readOnly: true).history(search: search, result: result, through: through,
                                                                     offset: offset, before: before, countTotal: countTotal)
        }
        return try await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
    }

    func contextualEvent(_ event: AuditEvent, session: AgentSession? = nil) -> AuditEvent {
        var event = event
        if event.context == nil, let current = session ?? sessions[event.sessionID] { event.context = AuditContext(session: current) }
        if let parent = ownerID(event.sessionID), parent != event.sessionID {
            event.originSessionID = event.sessionID
            event.sessionID = parent
            if event.source == "Claude 훅" { event.source = "Claude 백그라운드 훅" }
        }
        return event
    }

    func rememberAuditEvent(_ event: AuditEvent) {
        if let index = snapshot.events.firstIndex(where: { $0.id == event.id }) { snapshot.events[index] = event }
        else { snapshot.events.insert(event, at: 0) }
        if snapshot.events.count > 200 { snapshot.events.removeLast(snapshot.events.count - 200) }
    }

    @discardableResult func log(_ event: AuditEvent, session: AgentSession? = nil) -> Bool {
        let event = contextualEvent(event, session: session)
        do { try store.append(event); snapshot.health.auditError = nil }
        catch { snapshot.health.auditError = error.localizedDescription; return false }
        rememberAuditEvent(event)
        return true
    }

    @discardableResult func recordGuardDecision(_ risk: SystemCommandRisk, session: AgentSession,
                                                        identity: String, summary: String, source: String = "Claude 훅", screen: Bool = false) -> Bool {
        let outcome = (risk.blocksAutomatically ? "시스템 변경 감지 · 자동 승인 제외 · " : "자동 승인 보류 · ") + risk.rule.rawValue
        var event = AuditEvent(sessionID: session.id, summary: summary, outcome: outcome, source: screen ? "시스템 변경 보호" : source)
        if !screen {
            event.id = "guard:" + PromptDetector.fingerprint(session.id + "\n" + identity)
            if handledHookIDs.contains(event.id) { return true }
        }
        event.guardDecision = risk
        event = contextualEvent(event, session: session)
        do {
            let inserted = try screen ? store.recordScreenGuard(event, sessionID: session.id, identity: identity) : store.writeEvent(event, insertOnly: true)
            if !screen { _ = rememberHook(event.id) }
            if inserted {
                guardDecisionCounts[risk.rule.rawValue, default: [:]][risk.disposition.rawValue, default: 0] += 1
                rememberAuditEvent(event)
            }
            return true
        } catch { snapshot.health.auditError = error.localizedDescription; return false }
    }

    private func recordToolGuard(_ risk: SystemCommandRisk, identity: String, session: AgentSession, source: String) {
        // Some rules store a whole command in target. Keep only the classified
        // operand for these additional audit channels, never the tool payload.
        let operand = risk.kind == .fileDeletion || risk.rule == .systemFile ? risk.target : ""
        let metadata = SystemCommandRisk(risk.rule, target: operand, unresolved: risk.unresolved)
        recordGuardDecision(metadata, session: session, identity: identity, summary: metadata.title, source: source)
    }

    package func agyPermission(_ event: AgyHookRequest, from agent: ProcessRecord) -> JSONObject {
        var ignored = false
        return agyPermission(event, from: agent, didGuard: &ignored)
    }

    private func agyPermission(_ event: AgyHookRequest, from agent: ProcessRecord, didGuard: inout Bool) -> JSONObject {
        let session = sessions[agent.key]
        let resolvedCWD = (session?.cwd.isEmpty == false ? session?.cwd : nil) ?? agyProcessCWD(agent.pid) ?? ""
        return GuardPaths.$current.withValue(sessionGuardPaths(resolvedCWD)) {
            event.permission(automatic: session?.automatic == true && !snapshot.paused && !remoteInputStopped && !isAgyGloballyHeld,
                                    cwd: resolvedCWD.isEmpty ? nil : resolvedCWD) { risk in
                didGuard = true
                guard let id = event.toolCall?.id, !id.isEmpty else { return }
                let original = session ?? AgentSession(id: agent.key, agent: .agy, pid: agent.pid,
                    started: agent.started, tty: "/dev/" + agent.tty, cwd: resolvedCWD, terminal: .unknown)
                recordToolGuard(risk, identity: "agy:" + event.conversationId.lowercased() + ":" + id,
                                session: original, source: "agy 훅")
            }
        }
    }

    package func handleAgyHook(_ event: AgyHookRequest, from agent: ProcessRecord) -> JSONObject {
        if server != nil && agyOwnerRunToken == nil && agyOwnerLockBroken {
            // Running engine failed to pre-arm (or lost) `.agy-owner.lock`: deny every PreToolUse
            // so zero agy command dialogs can open while unarmed, and ignore non-PreToolUse with ZERO
            // state mutation or disk writes.
            guard event.hookEventName == .preToolUse else { return [:] }
            if !agyDurableInvalidationConfirmed {
                failClosedWithDurableAgyInvalidation(
                    snapshot.health.agyHoldReason ?? "agy 실행 상태 표식을 확보하지 못해 agy 훅을 차단했습니다.",
                    payload: "unarmed_agy_hook\n"
                )
            }
            return [
                "decision": "deny",
                "reason": "AutoApprove가 agy 실행 상태 표식을 확보하지 못해 안전을 위해 이 도구 호출을 차단했습니다."
            ]
        }
        if let activeToken = agyOwnerRunToken,
           !agyOwnerLock.isLiveActiveSlot(in: paths.directory, token: activeToken) {
            // Detect `.agy-owner.lock` unlink/replacement immediately on hook entry (even for hooks
            // that do not trigger a DB write), revoke our live token, release the dead fd, and durably
            // record failure at the live directory path.
            agyOwnerRunToken = nil
            agyOwnerLockBroken = true
            agyLastOwnActiveToken = nil
            agyOwnerLock.release()
            failClosedWithDurableAgyInvalidation(
                "agy 소유 상태 파일 경로가 변경·삭제되어 안전을 위해 agy 훅을 차단했습니다.",
                payload: "owner_path_lost_hook\n"
            )
            if event.hookEventName == .preToolUse {
                return [
                    "decision": "deny",
                    "reason": "AutoApprove가 agy 실행 상태 표식을 확보하지 못해 안전을 위해 이 도구 호출을 차단했습니다."
                ]
            }
            return [:]
        }
        var result: JSONObject = [:]
        endedAgySessionKeys.remove(agent.key)
        endedAgySessionUptimes.removeValue(forKey: agent.key)
        let conversation = event.conversationId.lowercased()
        let previous = agyEvents[agent.key]
        let stale = event.hookEventName != .sessionStart && retiredProviderEvent(agent.key, conversation)
        if !stale {
            if event.hookEventName == .sessionStart || event.hookEventName == .preInvocation {
                noteProviderTransition(agent.key, previous: previous?.conversationId ?? sessions[agent.key]?.providerID, current: conversation)
            }
            pruneAgyCleanSessions(forSessionID: agent.key, preservingConversationID: conversation)
        }
        let model = event.modelName ?? (previous?.conversationId == conversation ? previous?.modelName : nil)
        let recorded = event.modelName == nil ? (previous?.conversationId == conversation ? previous?.modelRecordedAt : nil) : Date()
        revokeAgyLease(agent.key)
        revokeAgyLeases(forConversation: conversation)
        var hookGuarded = false
        if event.hookEventName == .preToolUse {
            result = agyPermission(event, from: agent, didGuard: &hookGuarded)
        }
        let previousGuard = agyHookGuards[conversation] ?? AgyHookGuardState()
        var guardState = previousGuard
        let turnCompletedIdle: Bool
        let hadUnidentifiedBeforeHook = hasUnidentifiedActiveAgySession
        if agyReceiptStoreCorrupted {
            // Once permanently fail-closed (including init-op cap overflow), do not grow in-memory guard
            // maps or rebuild active-conversation sets on subsequent hooks. Ensure at least one durable
            // restart-visible invalidation is confirmed if a risky PreToolUse arrives so restart can
            // never accept an older clean snapshot.
            if event.hookEventName == .preToolUse, hookGuarded, !agyDurableInvalidationConfirmed {
                failClosedWithDurableAgyInvalidation(
                    snapshot.health.agyHoldReason ?? "보류 상태에서 위험 훅이 수신되어 agy 자동 승인을 수동 보류했습니다.",
                    payload: "corrupted_risky_hook\n"
                )
            }
            turnCompletedIdle = false
        } else {
            switch event.hookEventName {
            case .stop where event.isIdle:
                // Only clear guards owned by THIS PID so a sibling PID sharing the same conversation
                // can never clear another PID's unresolved risky guard or legacy unknown-owner guard.
                guardState.clearGuardsOwned(by: agent.key)
                if agyInitReadWasContended {
                    recordAgyPendingInitGuardOp(.clearOwnerIdle(conversation: conversation, owner: agent.key))
                }
                turnCompletedIdle = true
            case .preToolUse:
                if hookGuarded {
                    // Any fresh online risky hook permanently revokes prior-run restored-guard auto-recovery
                    // for this conversation, even when the callID/until-idle set value is identical OR init
                    // recovery reloads DB rows after lock contention.
                    agyOnlineRiskyConversations.insert(conversation)
                    agyRestoredGuardSnapshots.removeValue(forKey: conversation)
                    agyGuardRevisions[conversation, default: 0] &+= 1
                    if agyInitReadWasContended {
                        // Leave a crash/stop-safe init-pending sentinel (separate from permanent failure marker)
                        // under `.agy-owner.lock` so stopping or crashing before init contention clears ALWAYS
                        // fails closed on restart; if file creation fails, immediately trigger multi-channel
                        // durable invalidation (pre-allocated ownerFD dirty + unlink clean seal + failure marker + SQLite dirty).
                        let token = agyInitPendingSentinelToken ?? UUID().uuidString
                        do {
                            let created = try agyOwnerLock.withOwnership(in: paths.directory) {
                                Self.ensureAgyInitPendingSentinel(in: paths.directory, token: token)
                            }
                            if created {
                                agyInitPendingSentinelToken = token
                            } else {
                                failClosedWithDurableAgyInvalidation(
                                    "초기화 경합 중 위험 보류 표식을 저장하지 못했습니다.",
                                    payload: "init_sentinel_failed\n"
                                )
                            }
                        } catch AgyOwnerLockError.busy {
                            markAgyExternalConflict("다른 AutoApprove 인스턴스가 agy 영속 저장소를 사용 중입니다.")
                        } catch {
                            failClosedWithDurableAgyInvalidation(
                                "초기화 경합 중 위험 보류 표식을 저장하지 못했습니다.",
                                payload: "init_sentinel_failed\n"
                            )
                        }
                    }
                    if !agyReceiptStoreCorrupted {
                        if let callID = event.toolCall?.id, !callID.isEmpty {
                            guardState.addCallGuard(callID, owner: agent.key)
                            if agyInitReadWasContended {
                                recordAgyPendingInitGuardOp(.addCall(conversation: conversation, callID: callID, owner: agent.key))
                            }
                        } else {
                            guardState.addUntilIdleGuard(owner: agent.key)
                            if agyInitReadWasContended {
                                recordAgyPendingInitGuardOp(.addUntilIdle(conversation: conversation, owner: agent.key))
                            }
                        }
                    }
                }
                turnCompletedIdle = false
            case .postToolUse:
                if let callID = event.toolCall?.id, !callID.isEmpty {
                    let endedSnapshot = endedAgySessionKeys
                    guardState.clearCallGuard(callID, owner: agent.key, endedOwners: endedSnapshot)
                    if agyInitReadWasContended {
                        recordAgyPendingInitGuardOp(.clearCall(conversation: conversation, callID: callID, owner: agent.key, endedOwnersSnapshot: endedSnapshot))
                    }
                }
                turnCompletedIdle = false
            case .sessionStart, .preInvocation, .stop:
                // Never clear unresolved hook guards on SessionStart: reconnect/resume does not prove tool completion.
                turnCompletedIdle = false
            }
        }
        var guardPersisted = !isAgyGloballyHeld && agyHookGuardsInitialized
        if !agyReceiptStoreCorrupted && guardState != previousGuard {
            if guardState.isActive {
                agyHookGuards[conversation] = guardState
            } else {
                agyHookGuards.removeValue(forKey: conversation)
                agyRestoredGuardSnapshots.removeValue(forKey: conversation)
                pruneAgyConversationMetadata(for: conversation)
            }
            revokeAgyLeases(forConversation: conversation)
            guardPersisted = saveAgyPersistentState()
        } else if agyPersistenceDirty && !agyReceiptStoreCorrupted {
            scheduleAgyPersistenceRetry()
        }
        if event.hookEventName == .preToolUse, hookGuarded, !guardPersisted {
            if (result["decision"] as? String) != "deny" {
                result = [
                    "decision": "deny",
                    "reason": "AutoApprove가 위험 명령 보류 상태를 저장하지 못해 안전을 위해 이 도구 호출을 차단했습니다. 저장소 상태를 확인해주세요."
                ]
            }
        }
        // Retire only the provider projection. Tool guards above still belong
        // to the original call, including a late completion of a risky tool.
        if stale { return result }
        let state = AgyState(conversationId: conversation, isIdle: event.isIdle, modelName: model, modelRecordedAt: recorded)
        agyEvents[agent.key] = state
        agySessionObservedUptime[agent.key] = max(agySessionObservedUptime[agent.key] ?? 0, state.observedUptime)
        agyConversationObservedUptime[agent.key] = max(agyConversationObservedUptime[agent.key] ?? 0, state.observedUptime)
        agyKnownProcessRecords[agent.key] = (agent, max(agyKnownProcessRecords[agent.key]?.observedUptime ?? 0, state.observedUptime))
        agyDiscoveredConversations[agent.key] = conversation
        if hadUnidentifiedBeforeHook, !hasUnidentifiedActiveAgySession,
           agyDiscoveryObserved, !isAgyGloballyHeld, agyUnconfirmedReceipts.count >= 200 {
            scheduleAgyReceiptReconciliation(conversations: allUnconfirmedAgyConversations())
        }
        if event.hookEventName == .preToolUse || guardState.isActive {
            cancelAgyIdleChecks(forConversation: conversation)
        }
        if !agyReceiptStoreCorrupted && turnCompletedIdle {
            // Only the PID that actually finished its turn becomes clean — never clear a sibling PID's
            // pre-startup hold or unresolved guards just because it shares the same conversation UUID.
            if !guardState.isActive {
                agyObservedCleanSessions.insert(Self.agyCleanSessionKey(agent.key, conversation: conversation))
                // Require at least one full process discovery (`agyDiscoveryObserved`) before graduating
                // an entire conversation's unconfirmed receipts so unseen sibling PIDs cannot be missed.
                if agyDiscoveryObserved && !hasOtherActiveAgySession(conversation: conversation, excluding: agent.key) {
                    graduateAgyReceipts(conversation: conversation, upToStepInclusive: nil)
                } else if hasUnconfirmedAgyReceipts(for: conversation) {
                    scheduleAgyReceiptReconciliation(conversations: [conversation])
                }
            }
        } else if !agyReceiptStoreCorrupted, event.hookEventName == .sessionStart, !guardState.isActive {
            scheduleAgySessionStartCleanCheck(
                sessionID: agent.key,
                conversation: conversation,
                pid: agent.pid,
                started: agent.started,
                expectedRevision: state.revision
            )
        }
        if guardState.isActive {
            screens[agent.key]?.isCurrent = false
            screens[agent.key]?.scheduledID = nil
            for (sid, sess) in sessions where sess.agent == .agy &&
                (sess.providerID?.lowercased() == conversation || agyEvents[sid]?.conversationId.lowercased() == conversation) {
                screens[sid]?.isCurrent = false
                screens[sid]?.scheduledID = nil
            }
        } else if turnCompletedIdle {
            screens[agent.key]?.isCurrent = false
            screens[agent.key]?.scheduledID = nil
        }
        if var session = sessions[agent.key], session.phase != .ended {
            applyAgyState(state, to: &session, forcePhase: turnCompletedIdle)
            sessions[agent.key] = session
            if event.hookEventName == .stop, state.isIdle {
                wakeGroupMailbox(agent.key)
                if event.terminationReason == "NO_TOOL_CALL", let path = event.transcriptPath,
                   let groups = try? SessionGroupStore(directory: paths.directory).load(),
                   groups.contains(where: { group in group.members.contains { $0.agent == .agy && $0.conversationID.lowercased() == state.conversationId } }),
                   let turn = AgyTranscript.finalTurn(path: path, conversation: state.conversationId) {
                    let id = state.conversationId + ":" + String(turn.step)
                    receiveGroupTurn(conversation: state.conversationId, turn: id, prompt: turn.prompt, response: turn.answer)
                    noteGroupCompletion(agent.key, WorkCompletion(id: id, date: turn.date, summary: turn.answer),
                                        conversation: state.conversationId, prompt: turn.prompt, turn: id)
                }
            }
            publish()
        }
        return result
    }

    private func retireScreenGuard(_ sessionID: String) {
        guard let current = lastScreenGuard[sessionID] else { return }
        do {
            try store.discardSetting("screenGuardAudit:" + sessionID, matching: current)
            lastScreenGuard.removeValue(forKey: sessionID)
        } catch { snapshot.health.auditError = error.localizedDescription }
    }

    func receive(_ message: JSONObject, from peer: SocketConnection) {
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? JSONObject ?? [:]
        if method == "hookWait" {
            guard claudeHookWaitTasks[peer.id] == nil else { _ = peer.send(["error": "이 연결에는 이미 대기 중인 응답이 있습니다."]); return }
            let token = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                var response: JSONObject
                do { response = ["result": try await self.waitForClaudeHook(params)] }
                catch { response = ["error": error.localizedDescription] }
                guard !Task.isCancelled, self.claudeHookWaitTasks[peer.id]?.token == token else { return }
                self.claudeHookWaitTasks.removeValue(forKey: peer.id)
                if let id = message["id"] { response["id"] = id }
                _ = peer.send(response)
            }
            claudeHookWaitTasks[peer.id] = (token, task)
            return
        }
        if method == "codexAccountInspection" {
            Task { @MainActor [weak self] in
                guard let self else{return}
                var response:JSONObject
                do {response=["result":try await self.inspectCodexAccount(home:params["home"] as? String ?? NSHomeDirectory()+"/.codex").json]}
                catch {response=["error":error.localizedDescription]}
                if let id=message["id"] {response["id"]=id};_ = peer.send(response)
            }
            return
        }
        if method == "automatic", let id = params["sessionID"] as? String, params["enabled"] as? Bool == true,
           let session = sessions[id], projectCodexActivity(session).canReconnectCodexApprovals {
            Task { @MainActor [weak self] in
                guard let self else { return }
                var response: JSONObject
                do {
                    try await self.requestAutomatic(id, enabled: true)
                    response = ["result": ["enabled": true]]
                } catch { response = ["error": error.localizedDescription] }
                if let key = message["id"] { response["id"] = key }
                _ = peer.send(response)
            }
            return
        }
        if method == "diagnostics" {
            Task { @MainActor [weak self] in
                guard let self else{return}
                var response:JSONObject=["result":await self.diagnostics()]
                if let id=message["id"] {response["id"]=id}
                _ = peer.send(response)
            }
            return
        }
        if method == "mcp" {
            Task { @MainActor [weak self] in
                guard let self else { return }
                var response: JSONObject
                do { response = ["result": try await self.mcpAction(params)] }
                catch { response = ["error": error.localizedDescription] }
                if let id = message["id"] { response["id"] = id }
                _ = peer.send(response)
            }
            return
        }
        var result: JSONObject = [:]
        do {
            switch method {
            case "status": result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? JSONObject ?? [:]
            case "updateHealth":
                result = ["nodeID": try installationNodeID(), "pid": Int(getpid())]
                if let release = RemoteWebVersion.current { result["release"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(release)) }
            case "terminalTimings": result = try JSONSerialization.jsonObject(with:JSONEncoder().encode(RemoteTerminalPerformance.shared.snapshot())) as? JSONObject ?? [:]
            case "pause": try setPaused(params["paused"] as? Bool ?? true); result = ["paused": snapshot.paused]
            case "automatic":
                guard let id = params["sessionID"] as? String, let enabled = params["enabled"] as? Bool else { throw AppError.message("세션 ID와 설정값이 필요합니다.") }
                try setAutomatic(id, enabled: enabled); result = ["enabled": enabled]
            case "restart":
                // The same request as the session window's context menu, for one named session.
                guard let id = params["sessionID"] as? String, let session = sessions[id], session.phase != .ended,
                      session.agent != .shell else { throw AppError.message("실행 중인 에이전트 세션 ID가 필요합니다.") }
                let progress = restartSessions([id], resume: params["resume"] as? Bool ?? true)
                result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(progress)) as? JSONObject ?? [:]
            case "web":
                if let enabled = params["enabled"] as? Bool {
                    let port = (params["port"] as? Int).flatMap(UInt16.init(exactly:))
                    try setWebEnabled(enabled, port: port)
                }
                result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(webStatus)) as? JSONObject ?? [:]
            case "isolation":
                if let enabled = params["enabled"] as? Bool { try setNetworkIsolation(enabled) }
                result = ["enabled": networkIsolated]
            case "agyHook":
                if agyOwnerRunToken == nil && agyOwnerLockBroken {
                    let rawEventName = params["hookEventName"] as? String
                    if rawEventName == AgyHookRequest.Event.preToolUse.rawValue {
                        if !agyDurableInvalidationConfirmed {
                            failClosedWithDurableAgyInvalidation(
                                snapshot.health.agyHoldReason ?? "agy 실행 상태 표식을 확보하지 못해 agy 훅을 차단했습니다.",
                                payload: "unarmed_agy_hook\n"
                            )
                        }
                        throw AppError.message("agy 실행 소유권을 확보하지 못해 안전을 위해 agy 훅을 차단했습니다.")
                    }
                    if let rawEventName, let parsed = AgyHookRequest.Event(rawValue: rawEventName), parsed != .preToolUse {
                        // Non-PreToolUse hooks on an unarmed engine return `{}` with ZERO state or disk mutation.
                        result = [:]
                        break
                    }
                    throw AppError.message("agy 실행 소유권을 확보하지 못해 안전을 위해 agy 훅을 차단했습니다.")
                }
                guard let pid = peer.processID, let agent = try ProcessDiscovery.enclosingAgent(of: pid),
                      agent.agent == .agy, agent.tty != "??" else { throw AppError.message("agy 터미널을 확인할 수 없습니다.") }
                let event = try JSONDecoder().decode(AgyHookRequest.self, from: JSONSerialization.data(withJSONObject: params))
                guard UUID(uuidString: event.conversationId) != nil else { throw AppError.message("agy 대화 ID를 확인할 수 없습니다.") }
                result = handleAgyHook(event, from: agent)
            case "desktopGuard":
                if let enabled = params["enabled"] as? Bool { try setBackgroundComputerUseGuard(enabled) }
                result = ["enabled": backgroundComputerUseGuard]
            case "hook": result = params["autoapproveProtocol"] as? Int == 1 ? try handleClaudeHook(params) : handleHook(params)
            case "hookAck": try acknowledgeClaudeHook(params)
            case "claudeApprove":
                guard let id = params["sessionID"] as? String, let request = params["requestID"] as? String else { throw AppError.message("세션과 요청 ID가 필요합니다.") }
                try answerClaudeApproval(sessionID: id, requestID: request, enableAutomatic: params["enableAutomatic"] as? Bool ?? false,
                    at: Date())
            case "claudeRelease":
                guard let id = params["sessionID"] as? String, let request = params["requestID"] as? String else { throw AppError.message("세션과 요청 ID가 필요합니다.") }
                try releaseClaudeApproval(sessionID: id, requestID: request)
            case "register":
                guard let terminals = params["terminals"] as? [JSONObject], terminals.count <= 200 else { throw AppError.message("잘못된 터미널 등록입니다.") }
                peers[peer.id] = peer
                // Each VS Code window sends this every two seconds, including
                // windows without a managed CLI. Discovery separately rematches
                // saved registrations when a new process appears.
                if bridges[peer.id].map({ NSArray(array: $0).isEqual(to: terminals) }) != true {
                    bridges[peer.id] = terminals
                    matchBridge(peer.id, terminals: terminals)
                    for session in sessions.values where session.agent == .agy && session.bridgeID == peer.id {
                        if !agyVSCodeTerminalSupportsPermit(for: session) {
                            automationRuntime.cancelScreenApprovals(session.id)
                            revokeAgyLease(session.id)
                        } else if screens[session.id]?.reviewDetail == Self.agyOutdatedVSCodeDetail {
                            screens[session.id]?.reviewDetail = nil
                        }
                    }
                    let status = "연결됨 · \(bridges.count)개 창"
                    if snapshot.health.vscode != status { snapshot.health.vscode = status }
                    publish()
                }
                var sizes: JSONObject = [:]
                for session in sessions.values where session.bridgeID == peer.id {
                    if let terminalID = session.terminalID, let size = ProcessDiscovery.terminalSize(tty: session.tty) {
                        sizes[terminalID] = ["columns": size.columns, "rows": size.rows]
                    }
                }
                result = ["terminalSizes": sizes]
            case "screen":
                guard peers[peer.id] != nil, let terminalID = params["terminalID"] as? String,
                      let screen = params["screen"] as? String, screen.utf8.count <= 200_000,
                      let generation = params["generation"] as? String else { throw AppError.message("등록되지 않은 터미널 화면입니다.") }
                var channelChanged = false
                let appearance = TerminalAppearance.decode(params["appearance"], screen: screen)
                let cursor = TerminalCursor.decode(params["cursor"], screen: screen)
                for id in Array(sessions.keys) where sessions[id]?.agent != .shell && sessions[id]?.phase != .ended && sessions[id]?.bridgeID == peer.id && sessions[id]?.terminalID == terminalID {
                    channelChanged = channelChanged || (sessions[id]?.channel != .hook && sessions[id]?.channel != .vscodeScreen)
                    if sessions[id]?.channel != .hook { sessions[id]?.channel = .vscodeScreen }
                    receiveScreen(sessionID: id, raw: screen, generation: peer.id + ":" + generation, source: .vscodeScreen, appearance: appearance, cursor: cursor)
                }
                // receiveScreen publishes accepted observations itself. Ordinary
                // terminal output must not recalculate unrelated CLI questions.
                if channelChanged { publish() }
            case "actionResult":
                if let id = params["actionID"] as? String, let action = pendingActions[id], action.peerID == peer.id,
                   let receipt = params["success"] as? NSNumber, CFGetTypeID(receipt) == CFBooleanGetTypeID() {
                    pendingActions.removeValue(forKey: id)
                    releaseAgyVSCodePermit(actionID: id)
                    let succeeded = receipt.boolValue
                    if !succeeded { retryUnsentApproval(action.sessionID, dispatchID: action.dispatchID, generation: action.generation, delivery: .screenChanged) }
                    if succeeded {
                        finalizeAgyReservation(sessionID: action.sessionID, dispatchID: action.dispatchID, delivered: true)
                        watchDeliveredApproval(action.sessionID, dispatchID: action.dispatchID, generation: action.generation,
                            requestIdentity: action.requestIdentity, dispatchedAt: action.event.date)
                    }
                    var event = action.event
                    event.outcome = succeeded ? "승인 입력 전달" : "입력 미전달 · 새 화면 확인"
                    log(event)
                    scheduleScreenApproval(action.sessionID)
                    publish()
                }
            case "remoteInputResult":
                if let id = params["actionID"] as? String, let pending = remoteInputReplies[id], pending.peerID == peer.id {
                    remoteInputReplies.removeValue(forKey: id)
                    pending.continuation.resume(returning: params["success"] as? Bool == true)
                }
            case "revealResult":
                if let id = params["actionID"] as? String, let pending = remoteRevealReplies[id], pending.peerID == peer.id,
                   params["terminalID"] as? String == pending.terminalID {
                    remoteRevealReplies.removeValue(forKey: id)
                    let generation = params["nativeGeneration"] as? String
                    pending.continuation.resume(returning: params["success"] as? Bool == true && (generation?.utf8.count ?? 0) <= 256 ? generation : nil)
                }
            default: throw AppError.message("지원하지 않는 요청입니다.")
            }
            var response: JSONObject = ["result": result]
            if let id = message["id"] { response["id"] = id }
            _ = peer.send(response)
        } catch {
            var response: JSONObject = ["error": error.localizedDescription]
            if let id = message["id"] { response["id"] = id }
            _ = peer.send(response)
        }
    }

    private func matchBridge(_ peerID: String, terminals: [JSONObject]) {
        guard !terminals.isEmpty else { return }
        let candidates = sessions.values.filter { $0.phase != .ended }
        let identities = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, BridgeProcess(pid: $0.pid, tty: $0.tty)) })
        if bridgeAncestryRecords != records || bridgeAncestrySessions != identities {
            let byPID = ProcessDiscovery.index(records)
            bridgeAncestryRecords = records
            bridgeAncestrySessions = identities
            bridgeAncestors = identities.mapValues { identity in
                let tty = identity.tty.replacingOccurrences(of: "/dev/", with: "")
                return Set(ProcessDiscovery.ancestors(of: identity.pid, byPID: byPID)
                    .prefix { $0.tty == "??" || $0.tty == tty }.map(\.pid))
            }
        }
        for session in candidates {
            let id = session.id
            guard let ancestry = bridgeAncestors[id] else { continue }
            let matches = terminals.filter { terminal in
                guard let shellPID = (terminal["shellPID"] as? NSNumber)?.int32Value else { return false }
                return ancestry.contains(shellPID)
            }
            guard matches.count == 1, let match = matches.first, let terminalID = match["id"] as? String else { continue }
            sessions[id]?.terminal = .vscode; sessions[id]?.terminalID = terminalID; sessions[id]?.bridgeID = peerID
            sessions[id]?.terminalTitle = (match["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            if session.agent == .shell {
                sessions[id]?.channel = .none
                if match["executionActive"] as? Bool == true {
                    sessions[id]?.setPhase(.working, detail: "VS Code가 명령 실행 중임을 알렸습니다.")
                }
            } else if session.channel != .hook {
                let attached = match["streamAttached"] as? Bool == true
                if !attached {
                    clearScreen(id, keepRemote: false)
                    sessions[id]?.setPhase(.unknown, detail: "현재 CLI 출력에 연결되지 않아 작업 상태를 확인할 수 없습니다.")
                }
                sessions[id]?.channel = attached ? .vscodeScreen : .none
                sessions[id]?.detail = attached ? "VS Code 출력 연결됨. 지원하는 권한 확인을 감지합니다." : "기존 출력에는 연결할 수 없습니다. Claude 훅을 연결하거나, 확장이 연결된 상태에서 CLI를 다시 실행·이어하기 해주세요."
            }
        }
    }

    func disconnect(_ peerID: String) {
        claudeHookWaitTasks.removeValue(forKey: peerID)?.task.cancel()
        // Status clients and Claude helpers are short-lived socket connections,
        // not VS Code bridges. Their close cannot change bridge/session state.
        guard peers.removeValue(forKey: peerID) != nil else { return }
        bridges.removeValue(forKey: peerID)
        for id in Array(remoteInputReplies.keys) where remoteInputReplies[id]?.peerID == peerID {
            remoteInputReplies.removeValue(forKey: id)?.continuation.resume(throwing: AppError.message("VS Code 연결이 끊겼습니다. 입력을 다시 보내지 말고 화면을 확인해주세요."))
        }
        for id in Array(remoteRevealReplies.keys) where remoteRevealReplies[id]?.peerID == peerID {
            remoteRevealReplies.removeValue(forKey: id)?.continuation.resume(throwing: AppError.message("원래 편집기 창 연결이 끊겼습니다."))
        }
        for id in Array(bridgeWindowCaptures.keys) where bridgeWindowCaptures[id]?.binding.peerID == peerID {
            bridgeWindowCaptures.removeValue(forKey: id)?.capture.invalidate()
        }
        for id in Array(pendingActions.keys) where pendingActions[id]?.peerID == peerID {
            releaseAgyVSCodePermit(actionID: id)
            if let action = pendingActions.removeValue(forKey: id) {
                finalizeAgyReservation(sessionID: action.sessionID, dispatchID: action.dispatchID, delivered: false)
                var event = action.event
                event.outcome = "연결 끊김 · 입력 확인 필요"; log(event)
            }
        }
        for id in Array(sessions.keys) where sessions[id]?.bridgeID == peerID {
            sessions[id]?.bridgeID = nil; sessions[id]?.terminalID = nil
            if sessions[id]?.channel == .vscodeScreen { sessions[id]?.channel = .none; sessions[id]?.setPhase(.unknown, detail: "VS Code 연결이 끊겨 현재 상태를 확인할 수 없습니다.") }
            clearScreen(id, keepRemote: false)
            if sessions[id]?.agent == .agy, sessions[id]?.channel == .hook,
               let hookEvent = agyEvents[id], var current = sessions[id], current.phase == .approval {
                applyAgyState(hookEvent, to: &current, forcePhase: true)
                sessions[id] = current
            }
        }
        snapshot.health.vscode = bridges.isEmpty ? "확장 연결 대기" : "연결됨 · \(bridges.count)개 창"
        publish()
    }

    func clearScreen(_ id: String, keepRemote: Bool, preserveSummary:Bool = false) {
        textObservationFlights.removeValue(forKey: id); textObservationFrames.removeValue(forKey: id)
        groupReadScreens.removeValue(forKey: id)
        clearFencedCodexVerification(id)
        revokeAgyLease(id)
        cancelTerminalChoice(id)
        if sessions[id] == nil || sessions[id]?.phase == .ended {
            manuallyChangedTerminalChoices.removeValue(forKey: id); answeredTerminalChoices.removeValue(forKey: id)
            terminalChoiceFailures.removeValue(forKey: id)
            heldTerminalInputs.removeValue(forKey: id)
        }
        remoteMonitorFrames.removeValue(forKey: id)
        // A failed background monitor clears approval observations, not the
        // independent exact-target web stream. Its frames still expire and
        // every input validates the original process, TTY and foreground job.
        if !keepRemote {
            cancelRemoteInitialRead(id)
            claudeFeedbackDismissals.removeValue(forKey: id)
            remoteObservedScreens.removeValue(forKey: id); remoteFrames.removeValue(forKey: id); remoteScreenReads.removeValue(forKey: id)?.task.cancel()
        }
        remoteTerminalChanges[id]?.notify()
        if sessions[id] == nil || sessions[id]?.phase == .ended { remoteOrcaBindings.removeValue(forKey: id); remoteTerminalChanges.removeValue(forKey:id) }
        if preserveSummary, screens[id]?.hasDeliveryHistory == true {
            screens[id]?.isCurrent = false
            screens[id]?.scheduledID = nil
        } else {
            screens.removeValue(forKey:id)
        }
        activityTrackers.removeValue(forKey:id); screenObservedAt.removeValue(forKey:id)
        removeScreenAnalysis(id)
        if preserveSummary { return }
        sessions[id]?.pendingSummary = nil; sessions[id]?.pendingInTerminal = false
        sessions[id]?.pendingRequestID = nil
        sessions[id]?.systemCommandRisk = nil
        if sessions[id] == nil || sessions[id]?.phase == .ended { retireScreenGuard(id) }
    }

    private func removeScreenAnalysis(_ sessionID: String) {
        if let analysis = screenAnalyses.removeValue(forKey: sessionID) {
            screenAnalysisCacheBytes = max(0, screenAnalysisCacheBytes - analysis.analysis.sourceByteCount)
        }
    }

    private func pruneExpiredRemoteFrames() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextRemoteFramePruneAt else { return }
        nextRemoteFramePruneAt = now + 1
        guard !remoteFrames.isEmpty || !remoteScreenReads.isEmpty else { return }
        let date = Date()
        // A completed Task retains its full source output even after the frame
        // expires. Keep the existing reuse window, but do not pin visited
        // sessions indefinitely or evict a result another waiter still owns.
        let expiredReads = remoteScreenReads.compactMap { id, read in
            read.activeReaders == 0 && read.observedAt.map({ date.timeIntervalSince($0) >= Self.remoteReadCacheLifetime }) == true ? id : nil
        }
        for id in expiredReads { remoteScreenReads.removeValue(forKey: id) }
        let expired = remoteFrames.compactMap { id, value in
            date.timeIntervalSince(value.frame.observedAt) >= 10 ? id : nil
        }
        for id in expired { remoteFrames.removeValue(forKey: id) }
    }

    private func approvalGeneration(_ sessionID: String, _ host: ScreenHost) -> String { "\(host.rawValue):\(sessionID)" }

    package func receiveHostScreen(sessionID: String, raw: String, host: ScreenHost, at now: Date = Date()) {
        if let latest = remoteObservedScreens[sessionID]?.observedAt, latest > now { return }
        receiveScreen(sessionID: sessionID, raw: raw, generation: approvalGeneration(sessionID, host), source: host.channel, at: now)
    }

    public func receiveScreen(sessionID: String, raw: String, generation: String, source: ApprovalChannel? = nil, at now: Date = Date(), appearance: TerminalAppearance? = nil, cursor: TerminalCursor? = nil, display: TerminalTextSnapshot? = nil) {
        receiveScreen(sessionID: sessionID, raw: raw, generation: generation, source: source, at: now, appearance: appearance, cursor: cursor, display: display, precomputed: nil, screenContentsUnchanged: false)
    }

    private func receiveScreen(sessionID: String, raw: String, generation: String, source: ApprovalChannel? = nil, at now: Date = Date(), appearance: TerminalAppearance? = nil, cursor: TerminalCursor? = nil, display: TerminalTextSnapshot? = nil, precomputed: ScreenAnalysis?, screenContentsUnchanged: Bool) {
        guard let session = sessions[sessionID], session.agent != .shell, session.phase != .ended else { return }
        automationNeedsFreshScreen.remove(sessionID)
        if session.agent == .codex, session.automatic, session.codexApprovalBinding == nil, !snapshot.paused,
           (childParentLookup[sessionID] ?? .distantPast) <= now,
           raw.contains("• Started `/root/") || raw.contains("• Started /root/") {
            observeNewCodexChild(session)
        }
        let previousFrame = remoteObservedScreens[sessionID]
        // The monitor may observe the overlay after a profile query has
        // already finished. Keep the underlying welcome only across contiguous
        // status pages on this stream, never across a turn or another tab.
        var welcomeUnderStatus: String?
        if session.agent == .codex, let previousFrame, previousFrame.generation == generation,
           raw.prefix(1024).contains(">_ Session status"), CodexStatusIdentity.modalPage(raw) != nil {
            if let welcome = previousFrame.welcomeUnderStatus {
                welcomeUnderStatus = welcome
            } else if previousFrame.raw.prefix(1024).contains(">_ OpenAI Codex (v"),
                      CodexStatusIdentity.isWelcomeReset(previousFrame.raw) {
                welcomeUnderStatus = previousFrame.raw
            }
        }
        let tracksConversation = session.agent == .codex && !screenContentsUnchanged &&
            (profileConversationQueries[sessionID] != nil || profileConversations[sessionID] != nil || groupStatusIdentities[sessionID] != nil || codexDirectories[sessionID] != nil ||
             groupConversationStarts[sessionID]?.id != nil || session.codexApprovalBinding != nil || questionThreadBySession[sessionID] != nil ||
             sessionGroupBadges[sessionID]?.role == .leader || groupMCPIdentities.values.contains(where: { $0.runtimeID == sessionID }))
        let welcomeChanged = (tracksConversation || (!screenContentsUnchanged && codexConnectionIndicators[sessionID] != nil)) &&
            raw.prefix(1024).contains(">_ OpenAI Codex (v") &&
            !ScreenTextEquality.identical(previousFrame?.raw, raw) &&
            (previousFrame?.generation != generation || !ScreenTextEquality.identical(previousFrame?.welcomeUnderStatus, raw)) &&
            CodexStatusIdentity.isWelcomeReset(raw)
        if welcomeChanged && !tracksConversation {
            // An indicator established by diagnostics alone must never start clear recovery.
            codexConnectionIndicators.removeValue(forKey: sessionID)
        }
        if welcomeChanged && tracksConversation {
            let enteredWelcome = previousFrame.map { frame in
                !frame.raw.prefix(1024).contains(">_ OpenAI Codex (v") || !CodexStatusIdentity.isWelcomeReset(frame.raw)
            } == true
            let clearReceipt = groupStatusIdentities[sessionID]
            let receiptAlreadyCoversWelcome = clearReceipt?.contradictedRollout != nil &&
                groupConversationStarts[sessionID]?.id == clearReceipt?.conversationID.lowercased() &&
                (previousFrame?.observedAt ?? .distantPast) < (groupConversationStarts[sessionID]?.since ?? .distantPast)
            if enteredWelcome && !receiptAlreadyCoversWelcome {
                observeManualCodexClear(session)
                retireCodexDirectory(sessionID)
                tabConversationRetryAfter.removeValue(forKey: sessionID)
                if pollTask != nil { groupBadgeRefreshedAt = .distantPast }
            }
            profileConversationQueries.removeValue(forKey: sessionID)
            profileConversations.removeValue(forKey: sessionID)
            // On reconnect the very first frame can be the welcome screen left by the recorded clear.
            // Invalidate that receipt only on an observed transition into a new welcome screen.
            if clearReceipt?.contradictedRollout == nil || (enteredWelcome && !receiptAlreadyCoversWelcome) {
                if enteredWelcome, let previous = (groupStatusIdentities[sessionID]?.conversationID ?? groupConversationStarts[sessionID]?.id ??
                    codexDirectories[sessionID]?.id.uuidString).flatMap(UUID.init(uuidString:)) {
                    invalidatedGroupConversationIDs[sessionID, default: []].insert(previous)
                }
                groupStatusIdentities.removeValue(forKey: sessionID)
                transitionCodexConversation(sessionID, to: nil, at: now)
                codexConnectionIndicators.removeValue(forKey: sessionID)
                clearFencedCodexVerification(sessionID)
                groupConnectionObservation = nil
            }
            discardGroupMCPIdentities(for: sessionID)
        }
        // Registration and frame updates share this actor. A new observer starts
        // pending and reads the latest frame; an empty signal has no callback.
        // Avoid comparing a long Cocoa screen when nobody can use its notice.
        if remoteTerminalChanges[sessionID]?.hasObservers == true {
            if (!screenContentsUnchanged && !ScreenTextEquality.equal(previousFrame?.raw, raw)) || previousFrame?.generation != generation || previousFrame?.cursor != cursor || previousFrame?.appearance != appearance || previousFrame?.display != display { remoteTerminalChanges[sessionID]?.notify() }
        }
        remoteObservedScreens[sessionID] = RemoteObservedScreen(raw: raw, generation: generation, observedAt: now, appearance: appearance?.validated(for: raw), cursor: cursor?.validated(for: raw), display: display?.validated(), welcomeUnderStatus: welcomeUnderStatus)
        if session.agent == .agy {
            screenObservedAt[sessionID] = now
            if agyPersistenceDirty { scheduleAgyPersistenceRetry() }
            // Hook-guarded risks always fail closed. Safe 4-choice command dialogs are
            // corroborated off the MainActor against the owning conversation's live transcript.
            let screenChannel = agyScreenChannel(for: session)
            let hookEvent = agyEvents[sessionID]
            let screenHash = PromptDetector.fingerprint(raw)
            if let conversation = session.providerID ?? hookEvent?.conversationId,
               !isAgyGloballyHeld,
               !hasActiveAgyHookGuard(conversation: conversation),
               !session.cwd.isEmpty,
               screenChannel.isScreen, source == nil || source == screenChannel,
               let parsed = AgyCommandDialog.parse(raw) {
                let expectedCWD = session.cwd
                if let active = agyActiveLeases[sessionID],
                   active.conversation != conversation || active.generation != generation ||
                       active.screenHash != screenHash || active.cwd != expectedCWD {
                    revokeAgyLease(sessionID, cancelCorroboration: false)
                }
                if let inflight = agyCorroborationTasks[sessionID],
                   inflight.conversation == conversation,
                   inflight.generation == generation,
                   inflight.screenHash == screenHash,
                   inflight.cwd == expectedCWD {
                    return
                }
                agyCorroborationTasks.removeValue(forKey: sessionID)?.task.cancel()
                let token = UUID()
                let pid = session.pid, started = session.started
                let locate = agyProcessConversation, lookup = agyPendingApproval, readCWD = agyProcessCWD
                let task = Task { [weak self] in
                    let verified: AgyTranscript.PendingApproval? = await Task.detached(priority: .userInitiated) {
                        guard locate(pid, started) == conversation,
                              readCWD(pid) == expectedCWD else { return nil }
                        return lookup(conversation, parsed)
                    }.value
                    guard !Task.isCancelled, let self else { return }
                    guard self.agyCorroborationTasks[sessionID]?.token == token else { return }
                    self.agyCorroborationTasks.removeValue(forKey: sessionID)
                    guard let currentSession = self.sessions[sessionID],
                          currentSession.phase != .ended,
                          currentSession.pid == pid, currentSession.started == started,
                          currentSession.cwd == expectedCWD,
                          !self.isAgyGloballyHeld,
                          self.agyScreenChannel(for: currentSession) == screenChannel,
                          (currentSession.providerID ?? self.agyEvents[sessionID]?.conversationId) == conversation,
                          !self.hasActiveAgyHookGuard(conversation: conversation),
                          let observed = self.remoteObservedScreens[sessionID],
                          observed.generation == generation,
                          ScreenTextEquality.identical(observed.raw, raw) else { return }
                    guard let pending = verified else {
                        self.revokeAgyLease(sessionID, cancelCorroboration: false)
                        self.clearAgyScreenApproval(sessionID, raw: raw, generation: generation, at: now)
                        return
                    }
                    let requestIdentity = "agy:\(conversation):\(pending.step):\(pending.callIndex)"
                    if let active = self.agyActiveLeases[sessionID],
                       active.requestIdentity != requestIdentity {
                        self.revokeAgyLease(sessionID, cancelCorroboration: false)
                    }
                    if pending.step > 0 {
                        self.graduateAgyReceipts(conversation: conversation, upToStepInclusive: pending.step - 1)
                    }
                    if self.agyUnconfirmedReceipts.count >= 200 {
                        self.scheduleAgyReceiptReconciliation(conversations: self.allUnconfirmedAgyConversations())
                    }
                    let prompt = ApprovalPrompt(
                        summary: pending.command,
                        answer: "",
                        fingerprint: screenHash,
                        dialog: parsed.fullDialog,
                        requestIdentity: requestIdentity,
                        verifiedServerCommand: pending.command,
                        verifiedServerCommandCWD: expectedCWD,
                        agyToolName: pending.toolName
                    )
                    if self.screens[sessionID]?.generation != generation || self.screens[sessionID]?.prompt.requestIdentity != prompt.requestIdentity {
                        var state = ScreenState(raw: raw, prompt: prompt, generation: generation)
                        state.attempted = self.hasAgyReservation(sessionID: sessionID, requestIdentity: prompt.requestIdentity) ||
                            self.resetApprovalReceipts[sessionID]?.requestIdentity == prompt.requestIdentity
                        self.screens[sessionID] = state
                    } else {
                        if self.screens[sessionID]?.prompt.dialog != prompt.dialog { self.screens[sessionID]?.scheduledID = nil }
                        self.screens[sessionID]?.raw = raw
                        self.screens[sessionID]?.prompt = prompt
                        self.screens[sessionID]?.isCurrent = true
                    }
                    if let risk = self.screenApprovalRisk(prompt, agent: .agy, cwd: currentSession.cwd) {
                        self.revokeAgyLease(sessionID, cancelCorroboration: false)
                        self.screens[sessionID]?.scheduledID = nil
                        self.screens[sessionID]?.reviewDetail = risk.detail
                        let changed = currentSession.systemCommandRisk != risk ||
                            currentSession.pendingInTerminal != true ||
                            currentSession.pendingSummary != prompt.summary ||
                            currentSession.pendingRequestID != prompt.requestIdentity ||
                            currentSession.phase != .approval ||
                            currentSession.activityDetail != risk.detail
                        self.sessions[sessionID]?.systemCommandRisk = risk
                        self.sessions[sessionID]?.pendingInTerminal = true
                        self.sessions[sessionID]?.pendingSummary = prompt.summary
                        self.sessions[sessionID]?.pendingRequestID = prompt.requestIdentity
                        self.sessions[sessionID]?.setPhase(.approval, detail: risk.detail, at: now)
                        let hostTitle = ScreenHost(channel: screenChannel)?.title ?? "VS Code"
                        self.recordGuardDecision(risk, session: currentSession, identity: prompt.requestIdentity, summary: prompt.summary, source: "\(hostTitle) 화면")
                        if changed { self.publish() }
                        return
                    }
                    if !self.isAgySessionClean(sessionID, conversation: conversation) {
                        let detail = Self.agyPreStartupReviewDetail
                        self.revokeAgyLease(sessionID, cancelCorroboration: false)
                        self.screens[sessionID]?.scheduledID = nil
                        self.screens[sessionID]?.reviewDetail = detail
                        let changed = currentSession.systemCommandRisk != nil ||
                            currentSession.pendingInTerminal != true ||
                            currentSession.pendingSummary != prompt.summary ||
                            currentSession.pendingRequestID != prompt.requestIdentity ||
                            currentSession.phase != .approval ||
                            currentSession.activityDetail != detail
                        self.sessions[sessionID]?.systemCommandRisk = nil
                        self.sessions[sessionID]?.pendingInTerminal = true
                        self.sessions[sessionID]?.pendingSummary = prompt.summary
                        self.sessions[sessionID]?.pendingRequestID = prompt.requestIdentity
                        self.sessions[sessionID]?.setPhase(.approval, detail: detail, at: now)
                        if changed { self.publish() }
                        return
                    }
                    if !self.agyHostSupportsAtomicPermit(screenChannel, for: currentSession) {
                        let detail: String
                        if screenChannel == .vscodeScreen {
                            detail = Self.agyOutdatedVSCodeDetail
                        } else {
                            let hostTitle = ScreenHost(channel: screenChannel)?.title ?? "외부"
                            detail = "\(hostTitle) 터미널의 agy 승인은 전송 직전 화면·허가 취소를 원자 검증할 수 없어 터미널에서 직접 확인해주세요."
                        }
                        self.revokeAgyLease(sessionID, cancelCorroboration: false)
                        self.screens[sessionID]?.scheduledID = nil
                        self.screens[sessionID]?.reviewDetail = detail
                        let changed = currentSession.systemCommandRisk != nil ||
                            currentSession.pendingInTerminal != true ||
                            currentSession.pendingSummary != prompt.summary ||
                            currentSession.pendingRequestID != prompt.requestIdentity ||
                            currentSession.phase != .approval ||
                            currentSession.activityDetail != detail
                        self.sessions[sessionID]?.systemCommandRisk = nil
                        self.sessions[sessionID]?.pendingInTerminal = true
                        self.sessions[sessionID]?.pendingSummary = prompt.summary
                        self.sessions[sessionID]?.pendingRequestID = prompt.requestIdentity
                        self.sessions[sessionID]?.setPhase(.approval, detail: detail, at: now)
                        if changed { self.publish() }
                        return
                    }
                    self.sessions[sessionID]?.systemCommandRisk = nil
                    let reviewDetail = self.screens[sessionID]?.reviewDetail
                    let detail = reviewDetail ?? "agy가 명령의 1회 실행 승인을 기다리고 있습니다."
                    let needsTerminalReview = reviewDetail != nil
                    if currentSession.phase != .approval || currentSession.pendingRequestID != prompt.requestIdentity ||
                        currentSession.pendingSummary != prompt.summary || currentSession.systemCommandRisk != nil ||
                        currentSession.pendingInTerminal != needsTerminalReview ||
                        currentSession.activityDetail != detail {
                        self.sessions[sessionID]?.pendingInTerminal = needsTerminalReview
                        self.sessions[sessionID]?.setPhase(.approval, detail: detail, at: now)
                        self.sessions[sessionID]?.pendingSummary = prompt.summary
                        self.sessions[sessionID]?.pendingRequestID = prompt.requestIdentity
                        self.publish()
                    }
                    self.scheduleScreenApproval(sessionID)
                }
                agyCorroborationTasks[sessionID] = (token, conversation, generation, screenHash, expectedCWD, task)
                return
            }
            revokeAgyLease(sessionID)
            clearAgyScreenApproval(sessionID, raw: raw, generation: generation, at: now)
            return
        }
        // The original hook is still waiting in this app; screen input would be a second response path.
        guard !liveClaudeHooks.values.contains(where: { $0.request.sessionID == sessionID }) else { return }
        // A parked main terminal renders the child PTY. Its pixels cannot identify
        // which child owns the prompt; the child's hook is the response channel.
        guard !hasBackgroundChildren(sessionID), claudeParents[sessionID] == nil else { return }
        let analysis: ScreenAnalysis
        if let precomputed { analysis = precomputed }
        else if let cached = screenAnalyses[sessionID], cached.analysis.agent == session.agent, ScreenTextEquality.identical(cached.raw, raw) { analysis = cached.analysis }
        else {
            analysis = ScreenAnalysis(raw: raw, agent: session.agent)
        }
        removeScreenAnalysis(sessionID)
        // Keep repeated large scrollbacks cheap without allowing the analysis cache
        // to grow with session count or retain one unbounded screen per session.
        let screenBytes = analysis.sourceByteCount
        if screenBytes <= screenAnalysisCacheScreenLimit,
           screenAnalyses.count < 32,
           screenAnalysisCacheBytes + screenBytes <= screenAnalysisCacheTotalLimit {
            screenAnalyses[sessionID] = (raw, analysis)
            screenAnalysisCacheBytes += screenBytes
        }
        if session.agent == .claude {
            if let feedback = analysis.claudeFeedback {
                scheduleClaudeFeedbackDismissal(session, feedback: feedback, generation: generation)
            } else if analysis.activity.phase == .idle || analysis.prompt != nil || analysis.activity.phase == .working {
                claudeFeedbackDismissals.removeValue(forKey: sessionID)
            }
        }
        let sessionBeforeScreen = session
        let capacityBeforeScreen = capacityResumeProjection(for: sessionID)
        observeCapacity(sessionID,analysis:analysis,raw:raw,at:now)
        defer {
            scheduleSystemSafety(sessionID)
            observeCodexProgress(sessionID,raw:raw,generation:generation,at:now)
            // Native screen polling can deliver the same frame every 1–2 s.
            // Keep freshness and detector state current, but don't rebuild all
            // question, inbox and session projections unless this observation
            // changed something the UI can see.
            // Compare the unwrapped value directly, keeping every session field
            // in equality without promoting another 1 KiB value to Optional.
            let sessionChanged: Bool
            if let current = sessions[sessionID] {
                sessionChanged = current != sessionBeforeScreen
            } else {
                sessionChanged = true
            }
            if let current = sessions[sessionID], current.phase == .approval,
               sessionBeforeScreen.phase != .approval || current.pendingRequestID != sessionBeforeScreen.pendingRequestID {
                reportManualGroupPermission(current, screen: raw)
            }
            if sessionChanged || capacityResumeProjection(for: sessionID) != capacityBeforeScreen {
                publish()
            }
        }
        if analysis.capacityStop != nil {
            clearFencedCodexVerification(sessionID)
            sessions[sessionID]?.systemCommandRisk = nil
            // An error's empty composer accepts text, not the numeric permission answer.
            // Retire a previously queued approval before its asynchronous process check returns.
            screens.removeValue(forKey:sessionID)
            sessions[sessionID]?.pendingSummary = nil; sessions[sessionID]?.pendingInTerminal = false
            sessions[sessionID]?.pendingRequestID = nil
            activityTrackers.removeValue(forKey:sessionID)
            presentPhase(sessionID,analysis.activity,at:now)
            return
        }
        var prompt = analysis.prompt
        var fencedVerificationPending = false
        if prompt == nil, session.agent == .codex, ScreenHost(channel: session.channel) != nil, var fenced = analysis.fencedCodexPrompt {
            if let verified = validFencedCodexVerification(for: sessionID, generation: generation, dialogIdentity: fenced.identity, now: now) {
                fenced.verifiedServerCommand = verified.verification.serverCommand
                fenced.verifiedServerCommandCWD = verified.verification.serverCommandCWD
                fenced.verifiedServerItemKey = "\(verified.verification.threadID):\(verified.verification.turnID):\(verified.verification.itemID)"
                prompt = fenced
            } else {
                verifiedFencedCodexApprovals.removeValue(forKey: sessionID)?.lease.revoke()
                invalidatePromotedFencedScreen(sessionID)
                if canVerifyFencedCodex, session.automatic, !snapshot.paused, !remoteInputStopped {
                    fencedVerificationPending = scheduleFencedCodexVerification(session: session, generation: generation, prompt: fenced)
                }
            }
        } else if analysis.fencedCodexPrompt == nil {
            clearFencedCodexVerification(sessionID)
        }
        if session.agent == .codex, prompt == nil, analysis.fencedCodexPrompt == nil,
           [.working, .idle, .input].contains(analysis.activity.phase) {
            codexApprovalDaemon.clearedScreen(sessionID)
        }
        if let receipt = resetApprovalReceipts[sessionID],
           receipt.generation != generation || prompt.map({ $0.requestIdentity != receipt.requestIdentity && $0.hasRequestBoundary }) == true ||
           (prompt == nil && [.working, .idle, .input].contains(analysis.activity.phase)) {
            resetApprovalReceipts.removeValue(forKey: sessionID)
        }
        if session.channel == .hook {
            // A hook that already allowed the request must never be followed by a screen approval.
            // A released hook returns `{}` and leaves its request pending in the terminal, so the screen may answer it.
            // Ownership stays with the kind of request that was released: a question takes only a choice screen,
            // and a permission request takes only a permission dialog.
            let matchesReleasedRequest = session.phase == .input
                ? prompt == nil && analysis.request?.phase == .input
                : session.phase == .approval && prompt != nil
            guard matchesReleasedRequest, session.pendingInTerminal, let source, source.isScreen else { return }
            sessions[sessionID]?.channel = source
        } else if !session.channel.isScreen { return }
        screenObservedAt[sessionID] = now
        let resolved = analysis.request == nil && (analysis.activity.phase == .working || analysis.activity.phase == .idle)
        let inputActive = session.terminal == .terminal && resolved &&
            (screens[sessionID]?.hasDeliveryHistory == true || terminalChoiceFailures[sessionID] != nil) &&
            userInputHasPriority(sessionID)
        reconcileTerminalChoice(sessionID, choice: analysis.automaticChoice, generation: generation,
            resolved: resolved && !inputActive)
        guard let prompt else {
            sessions[sessionID]?.systemCommandRisk = nil
            let request = analysis.request
            let observation = analysis.activity
            let guarded = screens[sessionID].map { $0.generation == generation && $0.hasDeliveryHistory } == true
            // A draft or repaint during typing cannot retire a dispatch receipt
            // or replenish the retry budget. Never dispatch from this frame.
            if guarded && (observation.phase != .working || inputActive) ||
                screens[sessionID]?.generation == generation && request?.phase != .input &&
                (observation.phase == .unknown || request?.phase == .approval) {
                screens[sessionID]?.isCurrent = false
                screens[sessionID]?.scheduledID = nil
                if inputActive, guarded, observation.phase == .working {
                    confirmBackgroundWork(session, generation: generation)
                }
            } else {
                screens.removeValue(forKey: sessionID)
            }
            sessions[sessionID]?.pendingSummary = nil; sessions[sessionID]?.pendingInTerminal = false
            sessions[sessionID]?.pendingRequestID = nil
            if let request {
                activityTrackers.removeValue(forKey: sessionID)
                let reason = analysis.permissionHold?.reason
                let fingerprint = analysis.permissionHold?.fingerprint ?? PromptDetector.fingerprint(request.summary)
                let requestID = "screen:\(generation):\(fingerprint)"
                sessions[sessionID]?.setPhase(request.phase, detail: reason ?? "터미널에서 요청에 응답해주세요.", at: now)
                sessions[sessionID]?.pendingSummary = reason.map { request.choicesOnly ? $0 : $0 + "\n" + request.summary } ?? request.summary
                sessions[sessionID]?.pendingInTerminal = true
                sessions[sessionID]?.pendingRequestID = requestID
                if let reason, !fencedVerificationPending,
                   loggedFencedCodexHold[sessionID] != requestID,
                   sessionBeforeScreen.pendingRequestID != requestID || sessionBeforeScreen.activityDetail != reason {
                    loggedFencedCodexHold[sessionID] = requestID
                    log(AuditEvent(sessionID: sessionID, summary: "Codex 승인 화면 확인 필요", outcome: reason, source: "터미널 화면"))
                }
                return
            }
            if let process = records.first(where: { $0.pid == session.pid }), !process.isForeground {
                activityTrackers.removeValue(forKey: sessionID)
                sessions[sessionID]?.setPhase(.unknown, detail: "CLI가 터미널의 입력 대상이 아닙니다. 백그라운드 실행 또는 일시정지 상태를 확인해주세요.", at: now)
                return
            }
            let activity = activityTrackers[sessionID, default: ActivityTracker()].observe(observation, fingerprint: analysis.fingerprint, agent: session.agent, generation: generation, at: now)
            presentPhase(sessionID, activity, at: now)
            // A draft, blank repaint or selection is not proof that an already
            // answered permission is a new request. Only real work or a stable
            // empty composer can retire its single-use dispatch reservation.
            if activity.phase == .working || (activity.phase == .idle && !userInputHasPriority(sessionID)) { retireScreenGuard(sessionID) }
            if guarded,activity.phase == .idle,!userInputHasPriority(sessionID) {screens.removeValue(forKey:sessionID)}
            if childApprovalReceipts[sessionID] != nil, !automaticInputBusy(sessionID),
               activity.phase == .working || (activity.phase == .idle && !userInputHasPriority(sessionID)) {
                clearChildApprovalReceipt(sessionID)
            }
            return
        }
        activityTrackers.removeValue(forKey: sessionID)
        let risk = self.screenApprovalRisk(prompt,agent:session.agent,cwd:session.cwd) ?? groupHookRisk[sessionID]
        sessions[sessionID]?.systemCommandRisk = risk
        if let risk {
            let identity = "screen:" + generation + ":" + prompt.requestIdentity
            if lastScreenGuard[sessionID] != identity,
               recordGuardDecision(risk, session: session, identity: identity, summary: prompt.summary, screen: true) {
                lastScreenGuard[sessionID] = identity
            }
        } else if prompt.hasRequestBoundary {
            retireScreenGuard(sessionID)
        }
        if let risk, risk.blocksAutomatically { observeSystemSafety(sessionID, risk: risk, prompt: prompt, generation: generation, at: now) }
        if let existing = screens[sessionID], existing.isCurrent, existing.generation == generation, existing.prompt.identity == prompt.identity {
            screens[sessionID]?.raw = raw; screens[sessionID]?.prompt = prompt
            if let risk { screens[sessionID]?.scheduledID = nil; sessions[sessionID]?.pendingInTerminal = true; sessions[sessionID]?.activityDetail = risk.detail }
            scheduleScreenApproval(sessionID)
            return
        }
        // A CLI can replace one permission dialog with the next between screen polls.
        // A new command must not inherit the preceding command's single-use reservation.
        // Formatting or choice-hint changes alone still cannot replay a sent input.
        let previous = screens[sessionID].flatMap { prior -> ScreenState? in
            guard prior.generation == generation else { return nil }
            if prior.prompt.serverVerifiedFence || prompt.serverVerifiedFence {
                if let a = prior.prompt.verifiedServerItemKey, let b = prompt.verifiedServerItemKey {
                    return a == b ? prior : nil
                }
                return prior.prompt.identity == prompt.identity ? prior : nil
            }
            return (prior.prompt.requestIdentity == prompt.requestIdentity
                || !(prior.prompt.hasRequestBoundary && prompt.hasRequestBoundary)) ? prior : nil
        }
        var current = previous ?? ScreenState(raw: raw, prompt: prompt, generation: generation)
        if let receipt = resetApprovalReceipts[sessionID], receipt.generation == generation,
           receipt.requestIdentity == prompt.requestIdentity || !prompt.hasRequestBoundary {
            current.attempted = true
            current.reviewDetail = "초기화 전에 전달 중이던 입력의 결과를 확인해주세요. 같은 요청에는 자동으로 중복 입력하지 않습니다."
        }
        // Coalesce render changes while process validation is in flight. The adapter
        // still receives the latest complete original dialog for its final check.
        if current.prompt.requestIdentity != prompt.requestIdentity { current.scheduledID = nil; current.transientRetryCount = 0 }
        current.raw = raw; current.prompt = prompt; current.isCurrent = true
        screens[sessionID] = current
        sessions[sessionID]?.setPhase(.approval, detail: risk?.detail ?? current.reviewDetail ?? "터미널에서 실행 권한에 대한 응답을 기다리고 있습니다.", at: now)
        sessions[sessionID]?.pendingSummary = prompt.summary
        sessions[sessionID]?.pendingInTerminal = risk != nil || current.reviewDetail != nil
        sessions[sessionID]?.pendingRequestID = "screen:\(generation):\(prompt.requestIdentity)"
        sessions[sessionID]?.lastActivity = Date()
        scheduleScreenApproval(sessionID)
    }

    // During typing, a "working" repaint may be transient in the selected
    // tab. A different tab can still be starting a genuine new command.
    // Resolve that ambiguity at most once per receipt, off the UI thread.
    private func confirmBackgroundWork(_ session: AgentSession, generation: String) {
        let id = session.id, keyboard = nativeKeyboardActivity
        guard let state = screens[id], state.workFocusCheck == nil,
              state.reviewDetail == nil, !state.prompt.serverVerifiedFence, session.agent != .agy,
              !remoteUserInputHasPriority(id), keyboard.hasPriority(terminal: .terminal) else { return }
        let token = UUID()
        screens[id]?.workFocusCheck = token
        automationRuntime.launch(id) { [weak self] epoch in
            guard self?.screens[id]?.workFocusCheck == token else { return }
            let selected = await Task.detached(priority: .userInitiated) { keyboard.inputTargetTTY(.terminal) }.value
            guard let self, !Task.isCancelled, self.automationRuntime.epoch(id) == epoch,
                  let selected, selected.hasPrefix("/dev/"), selected != session.tty,
                  keyboard.hasPriority(terminal: .terminal), !self.remoteUserInputHasPriority(id),
                  self.sessions[id]?.tty == session.tty, self.sessions[id]?.started == session.started,
                  let current = self.screens[id], current.workFocusCheck == token,
                  current.generation == generation, current.dispatchID == state.dispatchID,
                  current.reviewDetail == nil, current.prompt.requestIdentity == state.prompt.requestIdentity else { return }
            guard current.isCurrent else { self.screens.removeValue(forKey: id); return }
            // The identical next prompt may already have arrived during the
            // lookup. Its process, keyboard and exact dialog are checked anew.
            self.screens[id] = ScreenState(raw: current.raw, prompt: current.prompt, generation: generation)
            self.scheduleScreenApproval(id)
        }
    }

    private func invalidatePromotedFencedScreen(_ id: String) {
        guard screens[id]?.prompt.serverVerifiedFence == true else { return }
        if screens[id]?.hasDeliveryHistory == true {
            screens[id]?.isCurrent = false
            screens[id]?.scheduledID = nil
        } else {
            screens.removeValue(forKey: id)
        }
    }

    func clearFencedCodexVerification(_ id: String) {
        fencedCodexVerificationTasks.removeValue(forKey: id)?.task.cancel()
        verifiedFencedCodexApprovals.removeValue(forKey: id)?.lease.revoke()
        fencedCodexCheckCooldown.removeValue(forKey: id)
        loggedFencedCodexHold.removeValue(forKey: id)
        invalidatePromotedFencedScreen(id)
    }

    private func fencedCodexThreadBinding(for session: AgentSession) -> FencedCodexThreadBinding {
        let id = session.id
        // A -> B -> clear may leave a much older approval selection A.
        // The directory tombstone outlives the in-memory clear epoch. It
        // fences the whole tab, including A, until a replacement is verified.
        if codexDirectories[id]?.retired == true { return .conflicted }
        // While a group clear or welcome reset is awaiting confirmation of the new
        // conversation ID, hold fenced verification rather than falling back to stale IDs.
        if let start = groupConversationStarts[id], start.id == nil, start.since > .distantPast {
            return .conflicted
        }
        let sources: [String?] = [
            session.codexApprovalBinding?.threadID,
            questionThreadBySession[id],
            groupConversationStarts[id]?.id,
            groupStatusIdentities[id]?.conversationID
        ]
        let validIDs = Set(sources.compactMap { raw -> String? in
            guard let raw, UUID(uuidString: raw) != nil else { return nil }
            return raw.lowercased()
        })
        if validIDs.count > 1 { return .conflicted }
        if let only = validIDs.first { return .bound(only) }
        return .unbound
    }

    private func validFencedCodexVerification(for sessionID: String, generation: String, dialogIdentity: String, now: Date = Date()) -> VerifiedFencedCodexApproval? {
        guard let verified = verifiedFencedCodexApprovals[sessionID],
              verified.generation == generation,
              verified.dialogIdentity == dialogIdentity,
              verified.lease.isValid(now: now),
              now.timeIntervalSince(verified.verifiedAt) < Self.fencedCodexVerificationTTL,
              let current = sessions[sessionID],
              current.agent == .codex,
              current.phase != .ended else {
            return nil
        }
        switch fencedCodexThreadBinding(for: current) {
        case .conflicted:
            return nil
        case .bound(let currentBound):
            if let initialBound = verified.boundThreadID {
                guard currentBound == initialBound, verified.rootThreadID == initialBound else { return nil }
            } else {
                guard currentBound == verified.rootThreadID else { return nil }
            }
        case .unbound:
            if verified.boundThreadID != nil { return nil }
        }
        return verified
    }

    @discardableResult
    private func scheduleFencedCodexVerification(session: AgentSession, generation: String, prompt: ApprovalPrompt) -> Bool {
        let id = session.id, dialogIdentity = prompt.identity, requestIdentity = prompt.requestIdentity
        guard let checker = codexQueue.corroborateFencedApproval else { return false }
        if let pending = fencedCodexVerificationTasks[id],
           pending.generation == generation, pending.dialogIdentity == dialogIdentity {
            return true
        }
        // Cancel any in-flight lookup for a previous request BEFORE checking cooldown
        // so switching A -> B (in cooldown) -> A cannot leave A's old lookup alive.
        fencedCodexVerificationTasks.removeValue(forKey: id)?.task.cancel()
        let initialBinding = fencedCodexThreadBinding(for: session)
        guard initialBinding != .conflicted else { return false }
        if let cooldown = fencedCodexCheckCooldown[id],
           cooldown.generation == generation, cooldown.dialogIdentity == dialogIdentity,
           cooldown.until > Date() {
            return false
        }
        let token = UUID()
        let epoch = automationRuntime.epoch(id)
        let transport = questionTransport
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.fencedCodexVerificationTasks[id]?.token == token {
                    self.fencedCodexVerificationTasks.removeValue(forKey: id)
                }
            }
            var resolvedTarget: CodexReplyTarget?
            var verification: FencedCodexVerification?
            do {
                let target: CodexReplyTarget
                switch initialBinding {
                case .bound(let knownThread):
                    target = try await transport.prepareQueue(session, knownThread)
                case .unbound:
                    target = try await transport.prepareMessage(session)
                case .conflicted:
                    return
                }
                resolvedTarget = target
                if target.queueAvailable {
                    verification = try await checker(target, session.cwd, prompt)
                }
            } catch {
                verification = nil
            }
            guard !Task.isCancelled,
                  self.fencedCodexVerificationTasks[id]?.token == token,
                  self.automationRuntime.epoch(id) == epoch,
                  !self.remoteInputStopped, !self.snapshot.paused,
                  let current = self.sessions[id], current.phase != .ended, current.automatic,
                  current.pid == session.pid, current.started == session.started,
                  current.tty == session.tty, current.cwd == session.cwd,
                  current.channel == session.channel else { return }
            let currentBinding = self.fencedCodexThreadBinding(for: current)
            let recordedBoundThread: String?
            switch (initialBinding, currentBinding) {
            case (_, .conflicted), (.conflicted, _):
                return
            case (.bound(let initialThread), .bound(let currentThread)):
                guard currentThread == initialThread,
                      resolvedTarget.map({ $0.threadID.lowercased() == initialThread }) ?? true else { return }
                recordedBoundThread = currentThread
            case (.bound, .unbound):
                return
            case (.unbound, .bound(let currentThread)):
                guard let resolvedTarget, currentThread == resolvedTarget.threadID.lowercased() else { return }
                recordedBoundThread = currentThread
            case (.unbound, .unbound):
                recordedBoundThread = nil
            }
            guard let observed = self.remoteObservedScreens[id], observed.generation == generation,
                  let rechecked = PromptDetector.detectServerVerifiedCodex(observed.raw),
                  rechecked.identity == dialogIdentity, rechecked.requestIdentity == requestIdentity else { return }
            if let verification, let resolvedTarget {
                let verifiedAt = Date()
                let lease = FencedCodexApprovalLease(expiresAt: verifiedAt.addingTimeInterval(Self.fencedCodexVerificationTTL))
                self.verifiedFencedCodexApprovals.removeValue(forKey: id)?.lease.revoke()
                self.verifiedFencedCodexApprovals[id] = VerifiedFencedCodexApproval(
                    token: token,
                    generation: generation,
                    dialogIdentity: dialogIdentity,
                    requestIdentity: requestIdentity,
                    verifiedAt: verifiedAt,
                    target: resolvedTarget,
                    boundThreadID: recordedBoundThread,
                    verification: verification,
                    lease: lease
                )
                self.fencedCodexCheckCooldown.removeValue(forKey: id)
                self.loggedFencedCodexHold.removeValue(forKey: id)
                self.receiveScreen(sessionID: id, raw: observed.raw, generation: generation, source: current.channel,
                    at: verifiedAt, appearance: observed.appearance, cursor: observed.cursor, display: observed.display,
                    precomputed: nil, screenContentsUnchanged: false)
            } else {
                self.fencedCodexCheckCooldown[id] = (generation, dialogIdentity, Date().addingTimeInterval(5))
                let hold = PromptDetector.codexPermissionHold(DetectionLines(observed.raw))
                let requestID = "screen:\(generation):\(hold.fingerprint)"
                if current.phase == .approval, current.pendingInTerminal, current.pendingRequestID == requestID,
                   self.loggedFencedCodexHold[id] != requestID {
                    self.loggedFencedCodexHold[id] = requestID
                    self.log(AuditEvent(sessionID: id, summary: "Codex 승인 화면 확인 필요", outcome: hold.reason, source: "터미널 화면"))
                    self.publish()
                }
            }
        }
        fencedCodexVerificationTasks[id] = (token, generation, dialogIdentity, task)
        return true
    }

    private func scheduleClaudeFeedbackDismissal(_ session: AgentSession, feedback: String, generation: String) {
        let id = session.id, identity = generation + ":" + feedback
        guard claudeFeedbackDismissals[id]?.identity != identity, !remoteInputStopped, !snapshot.paused,
              !hasOSPermissionWait(id), !userInputHasPriority(id), !automaticInputBusy(id),
              remoteInputReason(session) == nil else { return }
        let token = UUID()
        claudeFeedbackDismissals[id] = (identity, token)
        automationRuntime.launch(id) { [weak self] epoch in
            guard let self else { return }
            var keepReceipt = false
            defer {
                if !keepReceipt, self.claudeFeedbackDismissals[id]?.token == token {
                    self.claudeFeedbackDismissals.removeValue(forKey: id)
                }
            }
            @MainActor func authorize() throws {
                guard !Task.isCancelled, self.automationRuntime.epoch(id) == epoch, !self.remoteInputStopped,
                      !self.snapshot.paused, !self.hasOSPermissionWait(id), !self.restartingTerminal(id),
                      !self.nativeUserInputHasPriority(id), !self.settingSessionPolicy(id), !self.changingGoals.contains(id),
                      !self.hasBackgroundChildren(id), self.claudeParents[id] == nil,
                      !self.liveClaudeHooks.values.contains(where: { $0.request.sessionID == id }),
                      let current = self.sessions[id], current.phase != .ended, current.agent == .claude,
                      current.pid == session.pid, current.started == session.started, current.tty == session.tty,
                      self.claudeFeedbackDismissals[id]?.token == token,
                      let observed = self.remoteObservedScreens[id], observed.generation == generation,
                      ClaudeComposerReadiness.feedbackToDismiss(observed.raw) == feedback else { throw CancellationError() }
            }
            do {
                try authorize()
                let frame = try await self.remoteTerminal(sessionID: id, realtime: true, textOnly: true, requireFresh: true)
                try authorize()
                guard !self.userInputHasPriority(id), !self.automaticInputBusy(id), frame.inputReason == nil,
                      frame.keys.contains("characters"), ClaudeComposerReadiness.feedbackToDismiss(frame.screen) == feedback else { return }
                _ = try await self.remoteInput(["sessionID":id, "revision":frame.revision, "kind":"characters", "text":"0"],
                    automaticAuthorization: authorize, authorizationSource: "Claude 피드백 건너뛰기")
                keepReceipt = true
            } catch let error as RemoteHTTPError {
                keepReceipt = error.diagnostics?["delivery"] == "unknown"
            } catch {}
        }
    }

    func cancelTerminalChoice(_ id: String) {
        terminalChoiceTasks.removeValue(forKey: id)?.task.cancel()
    }

    // Once a tab yields, poll local activity only. During uninterrupted
    // typing, allow a sparse focus check in case the user changed tabs.
    private func approvalInputHasPriority(_ id: String, generation: String, backgroundOnly: Bool) async -> Bool {
        guard backgroundOnly, sessions[id]?.terminal == .terminal else {
            return await userInputHasPriority(id, backgroundOnly: backgroundOnly)
        }
        if let hold = heldTerminalInputs[id], hold.generation == generation {
            if ContinuousClock.now < hold.recheck && userInputHasPriority(id) { return true }
            heldTerminalInputs.removeValue(forKey: id)
        }
        let held = await userInputHasPriority(id, backgroundOnly: true)
        if held, remoteObservedScreens[id]?.generation == generation {
            heldTerminalInputs[id] = (generation, .now + .seconds(8))
        }
        return held
    }

    private func reconcileTerminalChoice(_ id: String, choice: TerminalChoiceQuestion?, generation: String, resolved: Bool) {
        // Keep the existing on-disk key so an update cannot replay an answered model menu.
        let savedKey = "retainedModelMenu:" + id
        if answeredTerminalChoices[id] == nil { answeredTerminalChoices[id] = store.value(savedKey) ?? "" }
        guard let choice else {
            cancelTerminalChoice(id)
            if resolved {
                manuallyChangedTerminalChoices.removeValue(forKey: id)
                terminalChoiceFailures.removeValue(forKey: id)
                if answeredTerminalChoices[id]?.isEmpty == false {
                    do { try store.set(savedKey, ""); answeredTerminalChoices[id] = "" } catch {}
                }
            }
            return
        }
        let identity = generation + ":" + choice.id
        let menuIdentity = PromptDetector.fingerprint(generation + "\n" + ([choice.question] + choice.options).map {
            $0.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
        }.joined(separator: "\n"))
        if terminalChoiceFailures[id]?.menu != menuIdentity { terminalChoiceFailures.removeValue(forKey: id) }
        let failures = terminalChoiceFailures[id]?.count ?? 0
        if let previous = manuallyChangedTerminalChoices[id], previous != identity { manuallyChangedTerminalChoices.removeValue(forKey: id) }
        if let pending = terminalChoiceTasks[id] {
            if pending.questionID == choice.id, pending.generation == generation, pending.revision == revision { return }
            cancelTerminalChoice(id)
        }
        let receipt = "terminalChoice:\(id):\(choice.id)"
        guard !remoteInputStopped, !snapshot.paused, effectiveAutomatic(id),
              !hasOSPermissionWait(id),!automationNeedsFreshScreen.contains(id),
              answeredTerminalChoices[id] != menuIdentity,
              failures < Self.maxUnsentAttempts,
              manuallyChangedTerminalChoices[id] != identity,
              !automaticInputBusy(id),
              let session = sessions[id], session.phase != .ended, session.channel.isScreen,
              remoteInputReason(session) == nil,
              savedReply(receipt) == nil || savedReply(receipt)?.canRetry == true,
              let index = choice.automaticIndex() else { return }
        guard questionAllowsAutomaticReply(choice, cwd: session.cwd) else { return }
        let background = session.terminal == .terminal && choice.backgroundSelection(for: choice.command(for: index)) != nil
            && screenAdapters[.terminal]?.backgroundInput != nil
        let source = choice.numericSubmission == true ? "터미널 질문 자동 응답" : "현재 모델 자동 유지"
        let token = UUID(), scheduledRevision = revision
        let delay = failures == 0 ? confirmationDelay : max(confirmationDelay, min(8, pow(2, Double(failures - 1))))
        let task = Task { [weak self] in
            guard let self else { return }
            var retry = false
            defer {
                if self.terminalChoiceTasks[id]?.token == token {
                    self.terminalChoiceTasks.removeValue(forKey: id)
                    if retry && !Task.isCancelled {
                        self.terminalChoiceFailures[id] = (menuIdentity, failures + 1)
                        if failures + 1 >= Self.maxUnsentAttempts {
                            self.sessions[id]?.pendingInTerminal = true
                            self.sessions[id]?.activityDetail = "자동 응답을 5회 전달하지 못했습니다. 터미널에서 확인해주세요."
                            self.publish()
                        } else {
                            self.reconcileTerminalChoice(id, choice: choice, generation: generation, resolved: false)
                        }
                    }
                }
            }
            var reserved = false
            do {
                try await Task.sleep(for: .seconds(delay))
                @MainActor func authorize() throws {
                    guard !Task.isCancelled, !self.hasOSPermissionWait(id),!self.remoteInputStopped, !self.snapshot.paused,
                          self.revision == scheduledRevision, self.effectiveAutomatic(id),
                          self.terminalChoiceTasks[id]?.token == token,
                          self.remoteObservedScreens[id]?.generation == generation,
                          let current = self.sessions[id], current.phase != .ended,
                          current.pid == session.pid, current.started == session.started, current.tty == session.tty,
                          current.channel == session.channel, current.screenHandle == session.screenHandle,
                          current.bridgeID == session.bridgeID, current.terminalID == session.terminalID else { throw CancellationError() }
                }
                try authorize()
                while await self.approvalInputHasPriority(id, generation: generation, backgroundOnly: background) {
                    try await Task.sleep(for: .seconds(1))
                    try authorize()
                }
                try authorize()
                let release = try await self.reserveQuestionWriter(id)
                defer { release() }
                try authorize()
                guard !self.automaticInputBusy(id) else { retry = true; return }
                let frame = try await self.remoteTerminal(sessionID: id, realtime: true, textOnly: background, requireFresh: background)
                try authorize()
                guard let current = frame.question, current.id == choice.id, frame.inputReason == nil,
                      current.options.indices.contains(index), current.options[index] == choice.options[index],
                      current.automaticIndex() == index,
                      self.questionAllowsAutomaticReply(current, cwd: self.sessions[id]?.cwd ?? session.cwd) else { return }
                // Persist before dispatch. Scrollback changes or an app restart
                // cannot replay an uncertain answer to this same model menu.
                try self.store.set(savedKey, menuIdentity); self.answeredTerminalChoices[id] = menuIdentity; reserved = true
                _ = try await self.replyTerminalQuestion(session, object: ["questionID": choice.id, "revision": frame.revision, "choice": index],
                    automaticAuthorization: authorize, authorizationSource: source, backgroundOnly: background)
            } catch {
                let failure = error as? RemoteHTTPError
                retry = (error is AutomationIPC.InputNotStarted) ||
                    (!reserved && (error as? AutomationIPC.Failure == .busy || error as? AutomationIPC.Failure == .timeout || failure?.status == 503)) ||
                    (failure?.diagnostics?["delivery"] == "not_started" && (failure?.diagnostics?["retryable"] == "true" || failure?.diagnostics?["reason"] == "terminal_focus"))
                if reserved, (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started",
                   self.answeredTerminalChoices[id] == menuIdentity,
                   self.terminalChoiceTasks[id] == nil || self.terminalChoiceTasks[id]?.token == token {
                    do { try self.store.set(savedKey, ""); self.answeredTerminalChoices[id] = "" } catch {}
                }
                if !Task.isCancelled, !self.snapshot.paused, self.sessions[id]?.phase != .ended {
                    let detail = source + " 입력을 완료하지 못했습니다. " + String(error.localizedDescription.prefix(1000))
                    if self.sessions[id]?.activityDetail != detail { self.sessions[id]?.activityDetail = detail; self.publish() }
                }
            }
        }
        terminalChoiceTasks[id] = TerminalChoiceTask(token: token, questionID: choice.id, generation: generation, revision: revision, task: task)
    }

    func saveSystemSafety(_ id: String, _ state: SystemSafetyState) throws {
        try store.set("systemSafety:" + id, String(decoding: try JSONEncoder().encode(state), as: UTF8.self))
        systemSafetyStates[id] = state; sessions[id]?.systemSafety = state.notice
    }

    private func observeSystemSafety(_ id: String, risk: SystemCommandRisk, prompt: ApprovalPrompt, generation: String, at now: Date) {
        if systemSafetyStates[id] == nil, let state = restoredSystemSafety(id) {
            systemSafetyStates[id] = state; sessions[id]?.systemSafety = state.notice
        }
        let previous = systemSafetyStates[id]
        if previous?.generation == generation, previous?.promptIdentity == prompt.requestIdentity,
           previous?.notice.phase != .guided { return }
        // Once guidance was visibly submitted, an identical new permission is
        // a new request. Fresh-screen checks still reject a stale monitor frame.
        let key = PromptDetector.fingerprint(id + "\n" + generation + "\n" + prompt.requestIdentity + "\n" + UUID().uuidString)
        let state = SystemSafetyState(notice: SystemSafetyNotice(id: key, risk: risk, request: prompt.summary, at: now),
            generation: generation, promptIdentity: prompt.requestIdentity)
        do {
            try saveSystemSafety(id, state)
        } catch {
            sessions[id]?.systemSafety = state.notice
            sessions[id]?.activityDetail = "보호 기록을 저장하지 못해 입력하지 않았습니다. " + error.localizedDescription
        }
    }

    func scheduleSystemSafety(_ id: String) {
        guard !hasOSPermissionWait(id),let state = systemSafetyStates[id], state.generation != nil,
              state.notice.phase != .guided, state.notice.phase != .uncertain,
              state.retryAfter.map({ $0 > Date() }) != true,
              !remoteInputStopped, !snapshot.paused, effectiveAutomatic(id), !automationNeedsFreshScreen.contains(id),
              !userInputHasPriority(id), !automaticInputBusy(id),
              let session = sessions[id], session.phase != .ended, session.channel.isScreen,
              !liveClaudeHooks.values.contains(where: { $0.request.sessionID == id }) else { return }
        let token = UUID()
        systemSafetyTasks[id] = token
        automationRuntime.launch(id) { [weak self] epoch in
            guard let self, self.systemSafetyTasks[id] == token else { return }
            self.automaticInputSessions.insert(id)
            defer {
                self.automaticInputSessions.remove(id)
                if self.systemSafetyTasks[id] == token { self.systemSafetyTasks.removeValue(forKey: id) }
                self.publish(); self.scheduleSystemSafety(id); self.scheduleScreenApproval(id)
            }
            await self.dispatchSystemSafety(session, noticeID: state.notice.id, automationEpoch: epoch)
        }
    }

    private func safetyInputAllowed(_ original: AgentSession, noticeID: String, automationEpoch: UInt64) -> Bool {
        guard !hasOSPermissionWait(original.id),!Task.isCancelled, automationRuntime.epoch(original.id) == automationEpoch,
              !automationNeedsFreshScreen.contains(original.id),
              !remoteInputStopped, !snapshot.paused, effectiveAutomatic(original.id), !userInputHasPriority(original.id),
              let current = sessions[original.id], current.phase != .ended, current.pid == original.pid,
              current.started == original.started, current.tty == original.tty, current.channel == original.channel,
              current.terminal == original.terminal, current.screenHandle == original.screenHandle,
              current.bridgeID == original.bridgeID, current.terminalID == original.terminalID,
              systemSafetyStates[original.id]?.notice.id == noticeID else { return false }
        return true
    }

    private func safetyRead(_ original: AgentSession) async throws -> String {
        if let host = ScreenHost(channel: original.channel), let adapter = screenAdapters[host] {
            let target = ScreenTarget(tty: original.tty, handle: original.screenHandle, sourcePID: original.pid, sourceStarted: original.started)
            let snapshot = try await adapter.readForValidation([target], host: host)
            guard let screen = snapshot.screens.first(where: { $0.tty == original.tty }) else { throw AppError.message("원본 화면 연결이 필요합니다.") }
            return screen.contents
        }
        guard let frame = remoteObservedScreens[original.id], Date().timeIntervalSince(frame.observedAt) < 6,
              frame.generation == systemSafetyStates[original.id]?.generation else { throw AppError.message("원본 편집기 화면을 기다리고 있습니다.") }
        return frame.raw
    }

    /// This path does not impersonate a user input or reopen a CLI. Every write
    /// rechecks the original foreground job and the exact current screen.
    private func safetyWrite(_ original: AgentSession, noticeID: String, automationEpoch: UInt64, expected: String, input: RemoteTerminalInput, fencedLease: FencedCodexApprovalLease? = nil) async throws -> TerminalDelivery {
        guard fencedLease?.isValid() != false else { return .screenChanged }
        let reader = processReader, live = try await Task.detached { try reader() }.value
        guard fencedLease?.isValid() != false,
              safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch),
              let process = live.first(where: { $0.pid == original.pid && $0.started == original.started && $0.agent == original.agent
                && "/dev/" + $0.tty == original.tty && $0.isForeground }) else { return .agentMissing }
        if let host = ScreenHost(channel: original.channel), let adapter = screenAdapters[host] {
            let job = live.filter { $0.tty == process.tty && $0.processGroup == process.processGroup }.map(\.pid)
            var target = ScreenTarget(tty: original.tty, handle: original.screenHandle, jobPIDs: job, sourcePID: original.pid,
                sourceStarted: original.started, sourceIdentity: original.terminal == .terminal ? terminalInputIdentity(original.pid) : nil)
            target.fencedApprovalLease = fencedLease
            guard original.terminal != .terminal || target.sourceIdentity != nil else { return .missingTarget }
            let fresh = try await safetyRead(original)
            guard fresh == expected, fencedLease?.isValid() != false,
                  safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch) else { return .screenChanged }
            return try await Task.detached {
                // Relay keys ordinarily tolerate output changes; safety actions don't.
                guard fencedLease?.isValid() != false else { return TerminalDelivery.screenChanged }
                guard try adapter.readForValidation([target]).screens.first(where: { $0.tty == target.tty })?.contents == expected else { return TerminalDelivery.screenChanged }
                guard try reader().contains(where: { $0.pid == original.pid && $0.started == original.started && $0.agent == original.agent
                    && "/dev/" + $0.tty == original.tty && $0.isForeground }) else { return .agentMissing }
                guard fencedLease?.isValid() != false else { return TerminalDelivery.screenChanged }
                return try adapter.input(target, expected, original.agent, input)
            }.value
        }
        guard fencedLease == nil,
              let observed = remoteObservedScreens[original.id], observed.raw == expected,
              observed.generation == systemSafetyStates[original.id]?.generation,
              let peerID = original.bridgeID, let peer = peers[peerID], let terminalID = original.terminalID else { return .screenChanged }
        let actionID = UUID().uuidString
        let sent: Bool = try await withCheckedThrowingContinuation { continuation in
            remoteInputReplies[actionID] = (peerID, continuation)
            if !peer.send(["method": "remoteInput", "id": actionID, "terminalID": terminalID, "screen": expected,
                "generation": String(observed.generation.dropFirst(peerID.count + 1)), "kind": input.kind.rawValue, "text": input.text,
                "expiresAt": Date().addingTimeInterval(2).timeIntervalSince1970 * 1000]) {
                remoteInputReplies.removeValue(forKey: actionID)?.continuation.resume(returning: false); return
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.remoteInputReplies.removeValue(forKey: actionID)?.continuation.resume(throwing: AppError.message("원본 입력의 전달 결과를 확인하지 못했습니다."))
            }
        }
        return sent ? .sent : .screenChanged
    }

    private func dispatchSystemSafety(_ original: AgentSession, noticeID: String, automationEpoch: UInt64) async {
        let id = original.id, deadline = Date().addingTimeInterval(45)
        var wrote = false
        func update(_ phase: SystemSafetyNotice.Phase, _ message: String, retry: TimeInterval? = nil) throws {
            guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch),
                  var state = systemSafetyStates[id], state.notice.id == noticeID else { return }
            state.notice.phase = phase; state.notice.message = message; state.notice.updatedAt = Date()
            state.retryAfter = retry.map { Date().addingTimeInterval($0) }
            try saveSystemSafety(id, state); publish()
        }
        do {
            while safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch), var state = systemSafetyStates[id], Date() < deadline {
                let raw = try await safetyRead(original)
                guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch) else { return }
                switch state.notice.phase {
                case .guided, .uncertain: return
                case .cancelling:
                    // A crash while Escape was in flight cannot replay that key.
                    try update(.uncertain, "시스템 변경은 승인하지 않았습니다. 거절 결과를 확인하지 못해 입력을 반복하지 않습니다."); return
                case .detected,
                     .unavailable where state.cancelledAt == nil:
                    var fencedLease: FencedCodexApprovalLease? = nil
                    let prompt: ApprovalPrompt?
                    if let direct = PromptDetector.detect(raw, agent: original.agent) {
                        prompt = direct
                    } else if original.agent == .codex,
                              var fenced = PromptDetector.detectServerVerifiedCodex(raw),
                              let gen = state.generation,
                              let verified = validFencedCodexVerification(for: id, generation: gen, dialogIdentity: fenced.identity) {
                        fenced.verifiedServerCommand = verified.verification.serverCommand
                        fenced.verifiedServerCommandCWD = verified.verification.serverCommandCWD
                        fencedLease = verified.lease
                        prompt = fenced
                    } else {
                        prompt = nil
                    }
                    guard let prompt, prompt.requestIdentity == state.promptIdentity,
                          self.screenApprovalRisk(prompt, agent: original.agent, cwd: original.cwd)?.blocksAutomatically == true else {
                        try update(.uncertain, "원본 요청이 바뀌어 입력하지 않았습니다. 현재 대화에서 안전하게 진행해주세요."); return
                    }
                    try update(.cancelling, "이 시스템 변경 요청을 거절하고 있습니다…")
                    wrote = true
                    let result = try await safetyWrite(original, noticeID: noticeID, automationEpoch: automationEpoch, expected: raw, input: RemoteTerminalInput(kind: .escape), fencedLease: fencedLease)
                    wrote = false
                    guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch) else { return }
                    guard result == .sent else {
                        try update(.unavailable, "시스템 변경은 승인하지 않았습니다. 원본 직접 입력 연결을 확인하면 안전한 대안 안내를 다시 시도합니다.", retry: 5); return
                    }
                    state = systemSafetyStates[id]!
                    state.cancelledAt = Date(); state.notice.phase = .cancelled
                    state.notice.message = "요청을 거절했습니다. 같은 대화의 빈 입력창을 확인하고 있습니다…"
                    try saveSystemSafety(id, state)
                    _ = log(AuditEvent(sessionID: id, summary: state.notice.request, outcome: "시스템 변경 거절 입력 전달", source: "시스템 변경 보호", answer: "Escape"))
                case .cancelled, .unavailable:
                    if state.draft != nil {
                        try update(.typing, "이미 입력한 안내문의 전달 상태를 확인하고 있습니다…"); continue
                    }
                    guard Date().timeIntervalSince(state.cancelledAt ?? state.notice.date) < 30 else {
                        try update(.uncertain, "요청을 거절했지만 빈 입력창을 확인하지 못했습니다. 다른 입력을 덮어쓰지 않았습니다."); return
                    }
                    guard let composer = SystemSafetyComposer.capture(raw, agent: original.agent, text: state.notice.risk.guidance) else {
                        try await Task.sleep(nanoseconds: 250_000_000); continue
                    }
                    state.draft = composer; state.notice.phase = .typing; state.notice.message = "같은 원본 대화에 안전한 대안을 입력하고 있습니다…"
                    try saveSystemSafety(id, state); publish()
                    wrote = true
                    let result = try await safetyWrite(original, noticeID: noticeID, automationEpoch: automationEpoch, expected: raw,
                        input: RemoteTerminalInput(kind: .characters, text: composer.text))
                    wrote = false
                    guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch) else { return }
                    if result != .sent {
                        state = systemSafetyStates[id]!; state.draft = nil; try saveSystemSafety(id, state)
                        try update(.cancelled, "입력 전 화면이 바뀌어 대안 안내를 기다리고 있습니다.", retry: 2); return
                    }
                case .typing, .draft, .submitting:
                    guard let composer = state.draft else { try update(.uncertain, "안내문의 전달 상태를 확인하지 못해 입력을 반복하지 않습니다."); return }
                    if composer.submitted(raw) {
                        try update(.guided, "시스템 변경을 거절하고 같은 대화에 안전한 대안을 전달했습니다.")
                        _ = log(AuditEvent(sessionID: id, summary: state.notice.request, outcome: "안전한 대안 안내 전달 확인", source: "시스템 변경 보호", answer: composer.text)); return
                    }
                    guard composer.draftReady(raw) else { try await Task.sleep(nanoseconds: 250_000_000); continue }
                    guard state.submitAttempts < 3 else {
                        try update(.uncertain, "대안 안내문은 입력됐지만 전송을 확인하지 못했습니다. 원본 입력창의 Enter를 확인해주세요."); return
                    }
                    try await Task.sleep(nanoseconds: 750_000_000)
                    let fresh = try await safetyRead(original)
                    guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch) else { return }
                    guard composer.draftReady(fresh) else { continue }
                    state = systemSafetyStates[id]!
                    state.submitAttempts += 1; state.notice.phase = .submitting; state.notice.message = "안내문 전송을 확인하고 있습니다…"
                    try saveSystemSafety(id, state); publish()
                    wrote = true
                    let result = try await safetyWrite(original, noticeID: noticeID, automationEpoch: automationEpoch, expected: fresh, input: RemoteTerminalInput(kind: .enter, relay: true))
                    wrote = false
                    guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch) else { return }
                    if result != .sent { try update(.draft, "같은 안내문을 확인한 뒤 Enter만 다시 시도합니다.", retry: 2); return }
                    try await Task.sleep(nanoseconds: 750_000_000)
                }
            }
            guard safetyInputAllowed(original, noticeID: noticeID, automationEpoch: automationEpoch), let state = systemSafetyStates[id] else { return }
            if state.cancelledAt != nil && state.draft == nil {
                try update(.cancelled, "시스템 변경을 거절했습니다. 같은 대화의 빈 입력창을 기다리고 있습니다.", retry: 2)
            } else { try update(.uncertain, "대안 안내의 전달을 확인하지 못해 입력을 반복하지 않습니다. 원본 대화를 확인해주세요.") }
        } catch {
            let phase: SystemSafetyNotice.Phase = wrote ? .uncertain : .unavailable
            try? update(phase, "시스템 변경은 승인하지 않았습니다. " + String(error.localizedDescription.prefix(600)), retry: wrote ? nil : 5)
        }
    }

    // MARK: Codex capacity stops

    /// Answers a capacity stop only for a screen-connected Codex session with auto-approval on.
    /// After a confirmed send, the next stop drawn is the next failure of the same run.
    /// 0.2.78 recorded a Goal command's full original footer in the audit, but
    /// not in the receipt. Migrate only a draft bound to that exact saved run.
    private func restoreLegacyResumeDraft(_ id: String, raw: String) {
        guard let session = sessions[id], session.automatic, let receipt = session.interruption,
              receipt.resumeUncertain == true, receipt.resumeStop == nil,
              receipt.resumeSubmissionCancelled != true, receipt.kind == .goalBlocked,
              receipt.resumeCommand == CodexCapacityStop.goalResumeText,
              let key = receipt.resumeIdentity, key.hasPrefix("goal:"),
              CodexResumeCheck.draftVisible(raw, text: CodexCapacityStop.goalResumeText) else { return }
        let cacheKey = id + ":" + receipt.id + ":" + key
        if legacyResumeDraftReceipts[cacheKey] == nil {
            guard let events = try? store.history(search: id, limit: 32, countTotal: false).events else { return }
            legacyResumeDraftReceipts[cacheKey] = events.compactMap { event in
                guard event.sessionID == id, event.answer == receipt.resumeCommand, let region = event.request else { return nil }
                let rows = PromptDetector.normalizedLines(region)
                guard CodexResumeCheck.goalStalled(rows), let composer = rows.lastIndex(where: CodexResumeCheck.isComposer) else { return nil }
                let identity = String(key.dropFirst("goal:".count))
                var stop = CodexCapacityStop(region: region, identity: identity)
                stop.continuationIdentity = identity; stop.kind = receipt.kind; stop.agent = session.agent
                stop.inputText = receipt.resumeCommand; stop.composerFooter = rows.dropFirst(composer + 1).joined(separator: "\n")
                return stop
            }
        }
        for stop in legacyResumeDraftReceipts[cacheKey] ?? [] {
            guard CodexResumeCheck.draftReady(raw, stop: stop) else { continue }
            sessions[id]?.interruption?.resumeStop = stop
            persistInterruption(id)
            return
        }
    }

    private func deferBlockedGoalToLeader(_ session: AgentSession, reason: String, at now: Date) -> Bool {
        let groups: [SessionGroup]
        do { groups = try SessionGroupStore(directory: paths.directory).load() }
        catch {
            groupBlockedGoals.insert(session.id)
            capacityStates.removeValue(forKey: session.id)
            return true
        }
        let live = groupConnectionObservation?.sessions ?? []
        let evidence = live.first { $0.id == session.id && $0.session.tty == session.tty && $0.session.cwd == session.cwd }
        var held = false
        for group in groups {
            let members = group.members.filter { member in
                guard member.agent == session.agent else { return false }
                if member.runtimeID == session.id { return true }
                guard let evidence else { return false }
                return SessionGroupMatching.policySession(member, in: live)?.id == evidence.id
            }
            if members.isEmpty {
                if group.members.contains(where: { member in
                    guard member.agent == session.agent, member.cwd == session.cwd,
                          member.runtimeID.flatMap({ sessions[$0] })?.phase == .ended || member.runtimeID.flatMap({ sessions[$0] }) == nil else { return false }
                    if let saved = member.tabShell?.terminalSessionID, let observed = evidence?.tabShell?.terminalSessionID, saved != observed { return false }
                    if let expected = UUID(uuidString: member.conversationID), let current = evidence?.conversationID.flatMap(UUID.init(uuidString:)), expected != current { return false }
                    return true
                }) {
                    held = true
                    if groupBadgeTask == nil, now.timeIntervalSince(groupBadgeRefreshedAt) > 4 { refreshSessionGroupBadges() }
                }
                continue
            }
            guard members.count == 1, let member = members.first else { held = true; continue }
            if let saved = UUID(uuidString: member.conversationID) {
                let ids = [evidence?.conversationID, session.codexApprovalBinding?.threadID].compactMap { $0.flatMap(UUID.init(uuidString:)) }
                if ids.contains(where: { $0 != saved }) {
                    held = true
                    if groupBadgeTask == nil, now.timeIntervalSince(groupBadgeRefreshedAt) > 4 { refreshSessionGroupBadges() }
                    continue
                }
            }
            let reviewers = group.goalReviewLeaders(for: member.id).subtracting([member.id])
            if reviewers.isEmpty, group.isLeader(member.id) {
                do {
                    if try groupMailbox().hasActiveWait(group: group.id, member: member.id) { held = true }
                } catch { held = true }
                continue
            }
            held = true
            if sessions[session.id]?.interruption?.needsAttention != true || sessions[session.id]?.interruption?.kind != .goalBlocked {
                sessions[session.id]?.interruption = SessionInterruption(id: UUID().uuidString, kind: .goalBlocked, detail: reason, date: now)
                _ = persistInterruption(session.id)
            }
            guard let event = sessions[session.id]?.interruption, let box = try? groupMailbox() else { continue }
            for leader in reviewers {
                let key = "goalBlocked:" + [group.id.uuidString, member.id.uuidString, leader.uuidString, event.id].joined(separator: ":")
                do {
                    guard try box.message(sourceKey: key) == nil else { continue }
                    let body = "[AutoApprove Goal 차단] " + member.diagnosticLabel + "의 Goal이 차단되었습니다. 마지막 상태 문구: " + reason +
                        "\nGoal 중지·삭제·수정·재개 여부를 결정해주세요."
                    _ = try box.enqueue(groupID: group.id, senderID: member.id, recipientID: leader, kind: .notice, text: body, sourceKey: key)
                    scheduleGroupMailboxDelivery()
                } catch { continue }
            }
        }
        if held { groupBlockedGoals.insert(session.id); capacityStates.removeValue(forKey: session.id) }
        else { groupBlockedGoals.remove(session.id) }
        return held
    }

    private func observeCapacity(_ id: String, analysis: ScreenAnalysis, raw: String, at now: Date) {
        restoreLegacyResumeDraft(id, raw: raw)
        guard let session = sessions[id], session.agent != .shell, session.phase != .ended else { return }
        if let reason = analysis.blockedGoalReason {
            if deferBlockedGoalToLeader(session, reason: reason, at: now) { return }
        } else if analysis.activity.phase == .working || analysis.activity.phase == .idle {
            groupBlockedGoals.remove(id)
        }
        if session.automatic, session.interruption?.resumeUncertain == true,
           session.interruption?.resumeSubmissionCancelled != true,
           let saved = session.interruption?.resumeStop,
           session.interruption?.resumeIdentity == saved.continuationKey,
           session.interruption?.resumeCommand == saved.continuationText,
           CodexResumeCheck.draftReady(raw, stop: saved) {
            let channel = ScreenHost(kind:session.terminal).flatMap { screenConnections[$0]?.enabled == true ? $0.channel : nil } ?? session.channel
            let adapter = ScreenHost(channel:channel).flatMap { screenAdapters[$0] }
            if channel.isScreen, adapter?.completeResume != nil || (channel == .vscodeScreen && session.bridgeID.flatMap({ peers[$0] }) != nil) {
                if var state = capacityStates[id] {
                    state.observedAt = now
                    if state.phase == .cancelled || state.phase == .sending { capacityStates[id] = state; return }
                    state.stop = saved; state.submitOnly = true
                    if state.phase != .waiting { state.phase = .waiting; state.deadline = now.addingTimeInterval(capacityUnsentRetryDelay); state.scheduledID = nil }
                    capacityStates[id] = state
                } else {
                    var state = CapacityState(phase: .waiting, stop: saved, channel: channel, attempt: 1,
                        deadline: now.addingTimeInterval(capacityUnsentRetryDelay), observedAt: now)
                    state.submitOnly = true; capacityStates[id] = state
                }
                scheduleCapacityResume(id); return
            }
        }
        let stop = analysis.capacityStop
        if let stop {
            var recoveryProcesses: [Int32:ProcessRecord]?
            rememberExitContext(session,records:records,byPID:&recoveryProcesses)
            if session.interruption?.needsAttention != true || session.interruption?.kind != stop.kind {
                sessions[id]?.interruption = SessionInterruption(id:UUID().uuidString,kind:stop.kind,detail:stop.error,date:now)
                persistInterruption(id)
            }
            readRecoveryConversation(id)
        } else if analysis.activity.phase == .working, session.interruption?.needsAttention == true {
            sessions[id]?.interruption?.recoveredAt = now
            sessions[id]?.interruption?.resumeUncertain = false
            persistInterruption(id)
        }
        let channel = ScreenHost(kind:session.terminal).flatMap { screenConnections[$0]?.enabled == true ? $0.channel : nil } ?? session.channel
        guard session.automatic, channel.isScreen else { capacityStates.removeValue(forKey: id); return }
        if var state = capacityStates[id] {
            if let stop {
                state.observedAt = now
                switch state.phase {
                case .sending:
                    capacityStates[id] = state
                case .sent:
                    let elapsed = now.timeIntervalSince(state.sentAt ?? now)
                    let newFailedTurn = failedTurnAdvanced(id, after: state.turnIdentity, at: now)
                    if stop.continuationKey != state.stop.continuationKey || state.workingObserved || newFailedTurn {
                        let attempt = elapsed >= capacityProgressWindow ? 1 : state.attempt + 1
                        startCapacityRun(id, stop: stop, channel: channel, attempt: attempt, at: now)
                    } else {
                        capacityStates[id] = state
                    }
                case .waiting, .unavailable, .review, .cancelled:
                    let advanced = state.phase == .review && failedTurnAdvanced(id, after: state.turnIdentity, at: now)
                    if stop.continuationKey != state.stop.continuationKey || advanced {
                        if advanced { sessions[id]?.interruption?.resumeUncertain = false; persistInterruption(id) }
                        startCapacityRun(id, stop: stop, channel: channel, attempt: advanced ? state.attempt + 1 : 1, at: now)
                    } else {
                        state.stop = stop; capacityStates[id] = state
                        if state.phase == .waiting, state.scheduledID == nil { scheduleCapacityResume(id) }
                        else if state.phase == .unavailable,
                                ScreenHost(channel: channel).flatMap({ screenAdapters[$0] }) != nil ||
                                    (channel == .vscodeScreen && session.bridgeID.flatMap({ peers[$0] }) != nil) {
                            startCapacityRun(id, stop: stop, channel: channel, attempt: state.attempt, at: now)
                        }
                    }
                }
            } else {
                let phase = analysis.activity.phase
                switch state.phase {
                case .sending: break
                case .sent:
                    if phase == .working { capacityStates[id]?.workingObserved = true }
                    let elapsed = now.timeIntervalSince(state.sentAt ?? now)
                    if elapsed > 10, CodexResumeCheck.draftVisible(raw, text: state.stop.continuationText) {
                        capacityStates[id]?.phase = .review
                    } else if phase == .idle || (phase != .unknown && elapsed >= capacityProgressWindow) {
                        sessions[id]?.interruption?.recoveredAt = now
                        sessions[id]?.interruption?.resumeUncertain = false
                        persistInterruption(id)
                        capacityStates.removeValue(forKey: id)
                    }
                case .review where CodexResumeCheck.draftVisible(raw, text: state.stop.continuationText):
                    break
                case .waiting, .unavailable, .review, .cancelled:
                    if phase != .unknown || CodexResumeCheck.composerChanged(raw, region: state.stop.region) {
                        capacityStates.removeValue(forKey: id)
                    }
                }
            }
        } else if let stop {
            startCapacityRun(id, stop: stop, channel: channel, attempt: 1, at: now)
        }
    }

    func presentPhase(_ id: String, _ observed: ActivityObservation, at now: Date) {
        // Turning idle is the moment a held group message can be typed, for every agent and screen
        // source; waking the delivery loop here replaces retrying held messages on a timer.
        let before = sessions[id]?.phase
        defer {
            if before != .idle, sessions[id]?.phase == .idle {
                wakeGroupMailbox(id)
                if pollTask != nil, sessions[id]?.agent == .codex, groupConversationStarts[id]?.id == nil,
                   sessionGroupBadges[id] != nil || codexDirectories[id] != nil {
                    groupBadgeRefreshedAt = .distantPast
                }
            }
        }
        var activity = observed
        // A custom Claude status line hides the idle composer from the screen reader. Claude still
        // records idle/busy for its own process, so an unreadable screen falls back to that record.
        // Waiting is never taken from the registry: approvals and answers need the parsed request.
        if activity.phase == .unknown, sessions[id]?.agent == .claude, let status = claudeRegistryStatus[id] {
            switch status {
            case "idle": activity = ActivityObservation(phase: .idle, detail: "Claude가 다음 지시를 기다리고 있습니다. (Claude 세션 기록 기준)")
            case "shell": activity = ActivityObservation(phase: .idle, detail: "Claude가 다음 지시를 기다리고 있습니다. 백그라운드 셸 작업은 계속 실행 중입니다. (Claude 세션 기록 기준)")
            case "busy": activity = ActivityObservation(phase: .working, detail: "Claude가 작업 중입니다. (Claude 세션 기록 기준)")
            default: break
            }
        }
        guard let state = capacityStates[id], state.phase != .sent else {
            sessions[id]?.setPhase(activity.phase, detail: activity.detail, at: now, monitoring: activity.monitoring)
            return
        }
        let detail = "\(state.stop.kind.title)로 \(sessions[id]?.agent.title ?? "CLI") 작업이 멈췄습니다."
        guard state.phase == .review else {
            sessions[id]?.setPhase(activity.phase, detail: detail, at: now, monitoring: activity.monitoring)
            return
        }
        sessions[id]?.setPhase(.input, detail: detail, at: now)
        sessions[id]?.pendingSummary = state.stop.kind.retryable
            ? "이어서 진행 요청의 전달 결과를 확인하지 못했습니다. 같은 입력은 다시 보내지 않습니다. 원본 입력창을 확인해주세요."
            : "인증 또는 설정 오류를 해결한 뒤 같은 세션에서 이어서 진행해주세요."
        sessions[id]?.pendingInTerminal = true
        sessions[id]?.pendingRequestID = "capacity:review:\(state.stop.identity)"
    }

    private func failedTurnIdentity(_ id: String, at now: Date) -> String? {
        guard let turn = codexTurns[id], now.timeIntervalSince(turn.observedAt) >= -5,
              now.timeIntervalSince(turn.observedAt) < 6, turn.state.status == "failed",
              let turnID = turn.state.turnID else { return nil }
        return turn.state.threadID + ":" + turnID
    }

    private func failedTurnAdvanced(_ id: String, after previous: String?, at now: Date) -> Bool {
        guard let previous, let next = failedTurnIdentity(id, at: now), next != previous,
              let thread = codexTurns[id]?.state.threadID else { return false }
        return previous.hasPrefix(thread + ":")
    }

    private func recoveryDelays(for kind: SessionInterruption.Kind) -> [TimeInterval] {
        switch kind {
        case .capacity: return capacityResumeDelays
        case .goalBlocked: return goalBlockedResumeDelays
        case .authentication, .configuration: return accountErrorResumeDelays
        case .transport, .api: return interruptionResumeDelays
        }
    }

    private func startCapacityRun(_ id: String, stop: CodexCapacityStop, channel: ApprovalChannel, attempt: Int, at now: Date) {
        if hasManualGoalHold(id) {return}
        let delays = recoveryDelays(for: stop.kind)
        var state = CapacityState(phase: .waiting, stop: stop, channel: channel, attempt: attempt,
            deadline: now, observedAt: now)
        state.turnIdentity = failedTurnIdentity(id, at: now)
        let previousIdentity = sessions[id]?.interruption?.resumeIdentity
        let advanced = failedTurnAdvanced(id, after: sessions[id]?.interruption?.resumeTurnIdentity, at: now)
        if advanced, sessions[id]?.interruption?.resumeUncertain == true {
            sessions[id]?.interruption?.resumeUncertain = false
            persistInterruption(id)
        }
        if stop.continuationText == CodexCapacityStop.goalResumeText, let receipt = sessions[id]?.interruption,
           receipt.resumeSubmissionCancelled == true, !advanced,
           receipt.resumeStop.map({ $0.continuationKey == stop.continuationKey }) ?? (receipt.detail == stop.error) {
            state.phase = .cancelled
        } else if delays.isEmpty || !stop.kind.retryable || (sessions[id]?.interruption?.resumeUncertain == true &&
            (previousIdentity == stop.continuationKey || previousIdentity == stop.identity ||
                (sessions[id]?.interruption?.resumeCommand == nil && previousIdentity == stop.legacyContinuationKey))) {
            state.phase = .review
            state.turnIdentity = sessions[id]?.interruption?.resumeTurnIdentity ?? state.turnIdentity
        } else if let confirmed = sessions[id]?.interruption?.resumeConfirmedAt,
                  previousIdentity == stop.continuationKey || previousIdentity == stop.identity,
                  !advanced {
            state.phase = .sent; state.sentAt = confirmed
            state.turnIdentity = sessions[id]?.interruption?.resumeTurnIdentity
        } else if ScreenHost(channel: channel).flatMap({ screenAdapters[$0] }) == nil &&
                    !(channel == .vscodeScreen && sessions[id]?.bridgeID.flatMap({peers[$0]}) != nil) {
            state.phase = .unavailable
        } else {
            state.deadline = now.addingTimeInterval(delays[min(attempt - 1,delays.count - 1)])
        }
        capacityStates[id] = state
        if state.phase == .waiting { scheduleCapacityResume(id) }
    }

    public func setCodexProgressRecoveryEnabled(_ enabled:Bool) throws {
        try store.set("codexProgressRecoveryEnabled",enabled ? "true":"false")
        snapshot.codexProgressRecoveryEnabled=enabled
        for id in Array(codexProgressJobs.keys) {cancelCodexProgressCheck(id)}
        codexProgressTrackers.removeAll()
        for id in sessions.keys {sessions[id]?.codexProgressRecovery=nil}
        publish()
    }
    public var codexLoginGroupStore:CodexLoginGroupStore {
        .init(directory:paths.directory.appendingPathComponent("codex-login-groups",isDirectory:true))
    }
    var codexIndependentLoginStore:CodexIndependentLoginStore {
        .init(directory:paths.directory.appendingPathComponent("codex-independent-sessions",isDirectory:true))
    }
    private func saveCodexProgress(_ id:String) throws {
        guard let value=codexProgressTrackers[id]?.status else {return}
        try store.set("codexProgressRecovery:"+id,String(decoding:JSONEncoder().encode(value),as:UTF8.self))
    }
    public func cancelCodexProgressCheck(_ id:String) {
        guard codexProgressJobs.removeValue(forKey:id) != nil else {return}
        codexProgressTrackers[id]?.set(.review,detail:"진행 확인을 취소했습니다. 이미 전달된 입력은 원래 Terminal에서 확인해주세요.")
        sessions[id]?.codexProgressRecovery=codexProgressTrackers[id]?.status
        try? saveCodexProgress(id);publish()
    }
    public func requestCodexProgressCheck(_ id:String) throws {
        guard let session=sessions[id],codexProgressEligible(session),session.phase == .working,
              !session.pendingInTerminal,!userInputHasPriority(id),!automaticInputBusy(id),codexProgressJobs[id]==nil,
              session.unansweredQuestions.allSatisfy({$0.hasLaterUserMessage == true}),
              let observed=remoteObservedScreens[id],abs(Date().timeIntervalSince(observed.observedAt))<6,
              let fingerprint=CodexProgressScreen.workingFingerprint(observed.raw),let adapter=screenAdapters[.terminal] else {
            throw RemoteHTTPError(409,"자동 승인이 켜진 원래 Terminal의 Codex 작업 화면과 빈 입력창을 먼저 확인해주세요.")
        }
        if codexProgressTrackers[id]==nil {codexProgressTrackers[id] = .init(fingerprint:fingerprint,generation:observed.generation,at:Date(),historyToken:codexProgressToken(id,at:Date()))}
        guard codexProgressTrackers[id]?.status.phase != .review else {throw RemoteHTTPError(409,"이전 확인의 전달 결과를 원래 Terminal에서 확인해주세요. 새 진척 신호를 감지하면 감시를 재개합니다.")}
        if let checked=codexProgressTrackers[id]?.status.checkedAt,Date().timeIntervalSince(checked)<30 {throw RemoteHTTPError(409,"최근 진행 확인 요청을 이미 처리했습니다. 원래 Codex의 반영 결과를 확인해주세요.")}
        let job=UUID(),history=codexProgressToken(id,at:Date()),generation=observed.generation
        codexProgressJobs[id]=job
        automationRuntime.launch(id) {[weak self] epoch in
            guard let self else {return}
            await self.performCodexProgressCheck(session,adapter:adapter,job:job,epoch:epoch,generation:generation,fingerprint:fingerprint,history:history)
        }
    }
    private func performCodexProgressCheck(_ original:AgentSession,adapter:ScreenHostAdapter,job:UUID,epoch:UInt64,generation:String,fingerprint:String,history:String?) async {
        let id=original.id
        var interruptWasSent=false
        func authorized()->Bool {
            guard !Task.isCancelled,codexProgressJobs[id]==job,automationRuntime.epoch(id)==epoch,
                  let current=sessions[id],codexProgressEligible(current,allowInterrupted:interruptWasSent),!userInputHasPriority(id),
                  current.pid==original.pid,current.started==original.started,current.tty==original.tty,
                  !current.pendingInTerminal,current.phase != .approval,current.phase != .input,
                  current.unansweredQuestions.allSatisfy({$0.hasLaterUserMessage == true}),
                  remoteObservedScreens[id]?.generation==generation else {return false}
            return true
        }
        guard authorized(),!automaticInputBusy(id) else {codexProgressJobs.removeValue(forKey:id);return}
        automaticInputSessions.insert(id)
        defer {automaticInputSessions.remove(id);if codexProgressJobs[id]==job {codexProgressJobs.removeValue(forKey:id)};scheduleScreenApproval(id);publish()}
        func stage(_ phase:CodexProgressRecovery.Phase,_ detail:String,attempt:Bool=false) throws {
            guard authorized() else {throw CancellationError()}
            codexProgressTrackers[id]?.set(phase,detail:detail,at:attempt ? Date():nil)
            sessions[id]?.codexProgressRecovery=codexProgressTrackers[id]?.status
            try saveCodexProgress(id);publish()
        }
        let reader=processReader,identityReader=terminalInputIdentity
        var event=AuditEvent(sessionID:id,summary:"Codex 진행 확인·이어가기",outcome:"진행 확인 준비",source:"Codex 진척 확인",context:AuditContext(session:original),request:"진척 신호가 없는 원래 Codex 확인",answer:CodexProgressRecovery.prompt)
        do {
            let live=try await Task.detached(priority:.utility) {try reader()}.value
            guard authorized(),let process=live.first(where:{$0.pid==original.pid && $0.started==original.started && "/dev/"+$0.tty==original.tty && $0.agent == .codex}),process.isForeground else {throw AppError.message("원래 CLI의 실행 정보가 바뀌었습니다.")}
            guard let identity=identityReader(original.pid),identity.processStart==original.started,identity.foregroundGroup==identity.processGroup else {throw AppError.message("원래 Codex의 직접 입력 연결을 확인해주세요.")}
            let target=ScreenTarget(tty:original.tty,jobPIDs:live.filter {$0.tty==process.tty && $0.processGroup==process.processGroup}.map(\.pid),sourcePID:original.pid,sourceStarted:original.started,sourceIdentity:identity)
            func read() async throws -> String {
                guard authorized() else {throw CancellationError()}
                let snapshot=try await adapter.readForValidation([target], host: .terminal)
                guard authorized(),snapshot.failures.isEmpty,snapshot.screens.filter({$0.tty==target.tty}).count==1,let raw=snapshot.screens.first(where:{$0.tty==target.tty})?.contents else {throw AppError.message("원래 Codex 화면을 새로 확인하지 못했습니다.")}
                return raw
            }
            func send(_ input:RemoteTerminalInput,expected:String) async throws {
                let single=singleProcessReader
                let verified=try await Task.detached(priority:.utility) {try single(original.pid).contains {$0.pid==original.pid && $0.started==original.started && "/dev/"+$0.tty==original.tty && $0.agent == .codex && $0.isForeground}}.value
                guard authorized(),verified else {throw CancellationError()}
                let result=try await Task.detached(priority:.utility) {try adapter.input(target,expected,.codex,input)}.value
                guard result == .sent else {throw AppError.message("입력 전달을 확인하지 못했습니다. 원래 Codex 화면을 확인해주세요.")}
            }
            let before=try await read()
            guard CodexProgressScreen.workingFingerprint(before)==fingerprint,codexProgressToken(id,at:Date())==history else {throw AppError.message("새 진척 신호나 입력을 감지해 중단하지 않았습니다.")}
            guard log(event) else {throw AppError.message("진행 확인 기록을 저장하지 못했습니다.")}
            try stage(.interrupting,"진행 여부를 확인하기 위해 원래 Codex에 Esc를 한 번 보냅니다.",attempt:true)
            try await send(.init(kind:.escape),expected:before)
            interruptWasSent=true
            event.outcome="Esc 전달 · 입력 대기 확인 중";_ = log(event)
            try stage(.waiting,"중단 후 빈 입력창을 확인하고 있습니다. 추가 Esc는 보내지 않습니다.")
            let deadline=Date().addingTimeInterval(codexProgressWaitSeconds)
            var ready:String?,previous:String?
            while Date()<deadline {
                try await Task.sleep(for:.milliseconds(300))
                let raw=try await read()
                if CodexProgressScreen.ready(raw) {
                    if previous==raw {ready=raw;break};previous=raw
                } else {
                    previous=nil
                    guard CodexProgressScreen.workingFingerprint(raw) != nil else {throw AppError.message("입력창·승인 요청이 바뀌어 진행 확인 메시지를 보내지 않았습니다.")}
                }
            }
            guard let ready else {throw AppError.message("Codex가 입력 대기로 돌아왔는지 확인하지 못했습니다. 자동 재입력 없이 원래 창 확인을 기다립니다.")}
            try stage(.asking,"진행 상황 보고 후 기존 작업을 이어가도록 요청합니다.")
            try await send(.init(kind:.submit,text:CodexProgressRecovery.prompt),expected:ready)
            event.outcome="진행 보고·이어가기 요청 전달";_ = log(event)
            try stage(.requested,"진행 보고·이어가기 요청을 전달했습니다. 새 출력과 기록 갱신을 계속 확인합니다.")
        } catch {
            event.outcome="진행 확인 중단·원본 확인 필요: "+String(error.localizedDescription.prefix(600));_ = log(event)
            if codexProgressJobs[id]==job {
                codexProgressTrackers[id]?.set(.review,detail:Task.isCancelled ? "자동 진행 확인이 취소됐습니다. 원래 Terminal의 입력 상태를 확인해주세요.":String(error.localizedDescription.prefix(1000)))
                sessions[id]?.codexProgressRecovery=codexProgressTrackers[id]?.status;try? saveCodexProgress(id)
            }
        }
    }

    func scheduleCapacityResume(_ id: String) {
        guard !hasOSPermissionWait(id),!remoteInputStopped, !automationNeedsFreshScreen.contains(id), systemSafetyStates[id]?.notice.isPending != true,
              let state = capacityStates[id], state.phase == .waiting, state.scheduledID == nil, !snapshot.paused, !userInputHasPriority(id), !automaticInputBusy(id) else { return }
        let scheduledID = UUID(), scheduledRevision = revision
        capacityStates[id]?.scheduledID = scheduledID
        let delay = max(0, state.deadline.timeIntervalSinceNow)
        automationRuntime.launch(id) { [weak self] epoch in
            if delay > 0 { do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return } }
            guard !Task.isCancelled, let self, self.automationRuntime.epoch(id) == epoch else { return }
            await self.dispatchCapacityResume(id, scheduledID: scheduledID, revision: scheduledRevision, automationEpoch: epoch)
        }
    }

    private func dispatchCapacityResume(_ id: String, scheduledID: UUID, revision scheduledRevision: UInt64, automationEpoch: UInt64) async {
        func current() -> (CapacityState, AgentSession, ScreenHostAdapter?)? {
            guard !hasOSPermissionWait(id), !hasManualGoalHold(id), !Task.isCancelled, automationRuntime.epoch(id) == automationEpoch, !automationNeedsFreshScreen.contains(id),
                  let state = capacityStates[id], state.scheduledID == scheduledID, state.phase == .waiting,
                  revision == scheduledRevision, !snapshot.paused, !userInputHasPriority(id), !automaticInputBusy(id), let session = sessions[id], session.automatic,
                  session.unansweredQuestions.allSatisfy({ $0.hasLaterUserMessage == true }),
                  session.phase != .ended, (session.channel == state.channel || ScreenHost(kind:session.terminal)?.channel == state.channel), Date() >= state.deadline,
                  Date().timeIntervalSince(state.observedAt) < 6 else { return nil }
            let adapter = ScreenHost(channel:state.channel).flatMap {screenAdapters[$0]}
            guard adapter != nil || (state.channel == .vscodeScreen && session.bridgeID.flatMap({peers[$0]}) != nil) else { return nil }
            return (state, session, adapter)
        }
        guard current() != nil else {
            if capacityStates[id]?.scheduledID == scheduledID { capacityStates[id]?.scheduledID = nil }
            return
        }
        let reader = processReader
        let live = try? await Task.detached(priority: .utility) { try reader() }.value
        guard let (state, session, adapter) = current(),
              let process = live?.first(where: { $0.pid == session.pid && $0.started == session.started && $0.agent == session.agent
                  && "/dev/" + $0.tty == session.tty }), process.isForeground else {
            if capacityStates[id]?.scheduledID == scheduledID { capacityStates[id]?.scheduledID = nil }
            return
        }
        if state.stop.continuationText == CodexCapacityStop.goalResumeText,
           deferBlockedGoalToLeader(session, reason: screenAnalyses[id]?.analysis.blockedGoalReason ?? state.stop.error, at: .now) {
            publish()
            return
        }
        capacityStates[id]?.phase = .sending; capacityStates[id]?.scheduledID = nil
        capacityStates[id]?.dispatchID = scheduledID
        var event = AuditEvent(sessionID: id, summary: "\(state.stop.kind.title) · 이어서 진행 요청 (\(state.attempt))",
            outcome: "이어서 진행 요청 · 결과 미확인", source: state.channel.title, context: AuditContext(session: session),
            request: state.stop.region, answer: state.stop.continuationText)
        guard log(event) else { capacityStates[id]?.phase = .review; publish(); return }
        sessions[id]?.interruption?.resumeUncertain = true
        sessions[id]?.interruption?.resumeConfirmedAt = nil
        sessions[id]?.interruption?.resumeIdentity = state.stop.continuationKey
        sessions[id]?.interruption?.resumeCommand = state.stop.continuationText
        sessions[id]?.interruption?.resumeStop = state.stop
        sessions[id]?.interruption?.resumeSubmissionCancelled = false
        let turnIdentity = failedTurnIdentity(id, at: Date())
        capacityStates[id]?.turnIdentity = turnIdentity
        sessions[id]?.interruption?.resumeTurnIdentity = turnIdentity
        guard persistInterruption(id) else { capacityStates[id]?.phase = .review; publish(); return }
        publish()
        let job = (live ?? []).filter { $0.tty == process.tty && $0.processGroup == process.processGroup }.map(\.pid)
        let target = ScreenTarget(tty: session.tty, handle: session.screenHandle, jobPIDs: job,
            sourcePID: session.pid, sourceStarted: session.started)
        let region = state.stop.region, text = state.stop.continuationText
        automaticInputSessions.insert(id)
        var superseded = false
        defer {
            automaticInputSessions.remove(id); scheduleScreenApproval(id)
            if superseded { scheduleCapacityResume(id) }
        }
        func ownsDelivery() -> Bool {
            !hasOSPermissionWait(id) && !Task.isCancelled && automationRuntime.epoch(id) == automationEpoch &&
                capacityStates[id]?.phase == .sending && capacityStates[id]?.dispatchID == scheduledID
                && sessions[id]?.phase != .ended
        }
        do {
            let delivery: ResumeDelivery
            if let adapter, let host = ScreenHost(channel: state.channel) {
                let submitOnly = state.submitOnly, stop = state.stop
                delivery = try await adapter.dispatchInput(host) {
                    if submitOnly { return try adapter.completeResume?(target, stop) ?? .typed }
                    return try adapter.resume(target, region, text)
                }
            } else { delivery = try await resumeBridgeSession(session,stop:state.stop,submitOnly:state.submitOnly,automationEpoch:automationEpoch) }
            switch delivery {
            case .sent: event.outcome = "이어서 진행 요청 전달"
            case .draft: event.outcome = "재시도 입력 작성 확인 · Enter 제출 대기"
            case .typed: event.outcome = "입력 확인 필요 · 이어서 진행 전송 미확인"
            case .screenChanged, .missingTarget, .agentMissing:
                event.outcome = "입력 미전달 · 새 화면 확인 (\(delivery.rawValue))"
            }
            guard ownsDelivery() else { superseded = true; log(event); publish(); return }
            switch delivery {
            case .sent:
                sessions[id]?.interruption?.resumeUncertain = false
                sessions[id]?.interruption?.resumeConfirmedAt = Date()
                capacityStates[id]?.phase = .sent; capacityStates[id]?.sentAt = Date(); capacityStates[id]?.unsent = 0
            case .draft:
                capacityStates[id]?.submitOnly = true
                capacityStates[id]?.phase = .waiting
                capacityStates[id]?.deadline = Date().addingTimeInterval(capacityUnsentRetryDelay)
            case .typed:
                capacityStates[id]?.phase = .review
            case .screenChanged, .missingTarget, .agentMissing:
                retryUnsentCapacity(id)
            }
        } catch {
            let notStarted = error is AutomationIPC.InputNotStarted || (error as? RemoteHTTPError)?.diagnostics?["delivery"] == "not_started"
            event.outcome = (notStarted ? "입력 미전달: " : "입력 확인 필요: ") + error.localizedDescription
            guard ownsDelivery() else { superseded = true; log(event); publish(); return }
            if notStarted { retryUnsentCapacity(id) }
            else { capacityStates[id]?.phase = .review }
        }
        capacityStates[id]?.dispatchID = nil
        log(event)
        persistInterruption(id)
        publish()
    }

    private func retryUnsentCapacity(_ id: String) {
        guard let state = capacityStates[id] else { return }
        // A rejected Return does not undo the text already written earlier.
        sessions[id]?.interruption?.resumeUncertain = state.submitOnly
        let unsent = state.unsent + 1
        capacityStates[id]?.unsent = unsent
        capacityStates[id]?.phase = .waiting
        let delays = recoveryDelays(for: state.stop.kind)
        let delay = unsent <= 1 || delays.isEmpty ? capacityUnsentRetryDelay :
            max(capacityUnsentRetryDelay, delays[min(unsent - 2, delays.count - 1)])
        capacityStates[id]?.deadline = Date().addingTimeInterval(delay)
    }

    @discardableResult func persistInterruption(_ id: String) -> Bool {
        guard let value = sessions[id]?.interruption else { return true }
        do {
            try store.set("interruption:\(id)",String(decoding:try JSONEncoder().encode(value),as:UTF8.self))
            return true
        } catch { snapshot.health.auditError = "작업 중단 상태를 저장하지 못했습니다. \(error.localizedDescription)"; return false }
    }

    private func resumeBridgeSession(_ session: AgentSession, stop: CodexCapacityStop, submitOnly: Bool = false, automationEpoch: UInt64) async throws -> ResumeDelivery {
        let id = session.id
        let region = stop.region, text = stop.continuationText
        guard let before = remoteObservedScreens[id], Date().timeIntervalSince(before.observedAt) < 6,
              submitOnly ? CodexResumeCheck.draftReady(before.raw, stop: stop) : CodexResumeCheck.ready(before.raw,region:region,text:text) else { return .screenChanged }
        func write(_ observed: RemoteObservedScreen, kind: String, value: String) async throws -> Bool {
            let reader = processReader, live = try await Task.detached { try reader() }.value
            guard !Task.isCancelled, automationRuntime.epoch(id) == automationEpoch, !remoteInputStopped, !snapshot.paused, !userInputHasPriority(id),
                  live.contains(where:{$0.pid == session.pid && $0.started == session.started && $0.agent == session.agent && "/dev/"+$0.tty == session.tty && $0.isForeground}),
                  let current = sessions[id], current.automatic, current.bridgeID == session.bridgeID, current.terminalID == session.terminalID,
                  let peerID = session.bridgeID, let peer = peers[peerID], let terminalID = session.terminalID,
                  remoteObservedScreens[id]?.raw == observed.raw, remoteObservedScreens[id]?.generation == observed.generation else { return false }
            let actionID = UUID().uuidString
            return try await withCheckedThrowingContinuation { continuation in
                remoteInputReplies[actionID] = (peerID,continuation)
                if !peer.send(["method":"remoteInput","id":actionID,"terminalID":terminalID,"screen":observed.raw,
                    "generation":String(observed.generation.dropFirst(peerID.count+1)),"kind":kind,"text":value,
                    "expiresAt":Date().addingTimeInterval(2).timeIntervalSince1970*1000]) {
                    remoteInputReplies.removeValue(forKey:actionID)?.continuation.resume(throwing:AppError.message("원본 편집기 연결이 끊겼습니다.")); return
                }
                Task { [weak self] in
                    try? await Task.sleep(for:.seconds(3))
                    self?.remoteInputReplies.removeValue(forKey:actionID)?.continuation.resume(throwing:AppError.message("원본 편집기의 입력 결과를 확인하지 못했습니다."))
                }
            }
        }
        if !submitOnly { guard try await write(before,kind:"characters",value:text) else { return .screenChanged } }
        let deadline = Date().addingTimeInterval(8)
        repeat {
            try await Task.sleep(for:.milliseconds(250))
            guard let after = remoteObservedScreens[id], after.generation == before.generation else { return .typed }
            let state = CodexResumeCheck.state(before:before.raw,after:after.raw,region:region,text:text)
            if state == .submitted { return .sent }
            if state == .draft {
                try await Task.sleep(for: .milliseconds(750))
                guard let stable = remoteObservedScreens[id], Date().timeIntervalSince(stable.observedAt) < 6,
                      CodexResumeCheck.draftReady(stable.raw, stop: stop) else { return .typed }
                guard try await write(stable,kind:"enter",value:"") else { return .typed }
                let until = Date().addingTimeInterval(4)
                repeat {
                    try await Task.sleep(for:.milliseconds(250))
                    if let next = remoteObservedScreens[id], next.generation == before.generation,
                       CodexResumeCheck.state(before:before.raw,after:next.raw,region:region,text:text) == .submitted { return .sent }
                } while Date() < until
                return remoteObservedScreens[id].map { CodexResumeCheck.draftReady($0.raw, stop: stop) } == true ? .draft : .typed
            }
        } while Date() < deadline
        return .typed
    }

    private func rememberExitContext(_ session: AgentSession, records: [ProcessRecord], byPID: inout [Int32:ProcessRecord]?) {
        guard session.automatic, session.phase != .ended else { return }
        if let ended = exitRecoveries[session.id], ended.state != .ready,
           ended.session.interruption?.id == session.interruption?.id { return }
        if byPID == nil { byPID = ProcessDiscovery.index(records) }
        guard let byPID,
              // A fresh process snapshot can briefly contain both sides of PID
              // reuse. The ancestry index intentionally keeps its first entry,
              // but the managed session must bind to its exact start identity.
              let indexedProcess = byPID[session.pid],
              let process = indexedProcess.started == session.started
                ? indexedProcess
                : records.first(where: { $0.pid == session.pid && $0.started == session.started }),
              let shell = ProcessDiscovery.ancestors(of:process.parent,byPID:byPID).first(where: {
                  $0.tty == process.tty && SessionExitRecovery.isShell($0)
              }) else { return }
        let conversation = session.agent == .codex ? questionThreadBySession[session.id] : session.providerID
        var context = SessionExitRecovery(session:session,process:process,shell:shell,conversationID:conversation)
        context.conversationID = context.conversationID ?? exitRecoveries[session.id]?.conversationID
        context.codexLaunch = exitRecoveries[session.id]?.codexLaunch
        exitRecoveries[session.id] = context
        if session.agent == .codex,context.codexLaunch == nil,exitLaunchReads[session.id] == nil {
            let id=session.id,pid=session.pid,started=session.started
            let read=Task.detached(priority:.utility) {try? CodexSessionLaunch.capture(process)}
            exitLaunchReads[id]=read
            Task { [weak self] in
                let captured=await read.value
                guard let self,!read.isCancelled,!remoteInputStopped,
                      exitRecoveries[id]?.session.pid==pid,exitRecoveries[id]?.session.started==started else{return}
                exitRecoveries[id]?.codexLaunch=captured
                if sessions[id]?.phase == .ended {saveExitRecoveries()}
            }
        }
    }

    private func readRecoveryConversation(_ id: String) {
        guard let session = sessions[id], session.phase != .ended, session.interruption?.needsAttention == true,
              exitRecoveries[id]?.conversationID == nil,
              conversationReads.insert(id).inserted else { return }
        let current = records
        let epoch = automationRuntime.epoch(id)
        Task { [weak self] in
            guard let self else { return }
            defer { conversationReads.remove(id) }
            let value = await currentPTYConversation(session,records:current)
            guard !Task.isCancelled, automationRuntime.epoch(id) == epoch, let value, UUID(uuidString:value) != nil else { return }
            exitRecoveries[id]?.conversationID = value.lowercased()
            if sessions[id]?.phase == .ended { saveExitRecoveries() }
        }
    }

    private func transitionExit(_ id: String, to state: SessionExitRecovery.State, after delay: TimeInterval? = nil, detail: String? = nil) {
        guard var context = exitRecoveries[id], let current = sessions[id] else { return }
        context.session = current
        context.transition(to: state, after: delay, detail: detail)
        exitRecoveries[id] = context
        sessions[id]?.interruption = context.session.interruption
    }

    func prepareExitRecovery(_ id: String, userEnded: Bool = false) {
        guard let session = sessions[id], let error = session.interruption, error.needsAttention else { return }
        sessions[id]?.interruption?.processEnded = true
        if var context = exitRecoveries[id] {
            // A late SessionEnd can disarm an earlier discovery-based plan. A
            // second discovery must not rearm the same user-terminated turn.
            guard context.state == .ready || userEnded && (context.state.pending || context.state == .unavailable) else { return }
            context.automaticAtExit = context.automaticAtExit ?? session.automatic
            context.conversationID = context.conversationID ?? SessionExitRecovery.conversation(in:remoteObservedScreens[id]?.raw ?? "")
            exitRecoveries[id] = context
            let eligible = context.mayResumeAutomatically && !userEnded && error.resumeUncertain != true && capacityStates[id]?.phase != .cancelled
            let detail: String
            if userEnded { detail = "사용자가 Claude 세션을 종료하거나 전환했습니다. 자동으로 다시 열지 않습니다." }
            else { detail = eligible ? "원본 셸과 같은 대화를 확인한 뒤 자동 복구합니다." : "자동 복구가 꺼졌거나 입력 결과 확인이 필요합니다." }
            transitionExit(id, to: eligible ? .scheduled : .review, after: eligible ? recoveryDelays(for: error.kind).first ?? 5 : nil, detail: detail)
            if eligible && session.agent == .codex {
                let token = SessionExitRecovery.Attempt(), keyboard = nativeKeyboardActivity, tty = session.tty, terminal = session.terminal
                exitRecoveryTasks[id] = token
                Task { [weak self] in
                    let targeted = await Task.detached(priority: .userInitiated) {
                        await keyboard.recentExitInput(terminal: terminal, tty: tty)
                    }.value
                    guard let self, exitRecoveryTasks[id] === token else { return }
                    exitRecoveryTasks.removeValue(forKey: id)
                    if targeted, exitRecoveries[id]?.state.pending == true {
                        transitionExit(id, to: .review, detail: "종료 직전에 이 탭에 사용자 입력이 있었습니다. 같은 대화를 다시 열지 확인해주세요.")
                        persistInterruption(id); saveExitRecoveries(); publish()
                    }
                }
            }
        } else {
            sessions[id]?.interruption?.recoveryStatus = (userEnded ? SessionExitRecovery.State.review : .unavailable).status
            sessions[id]?.interruption?.recoveryDetail = userEnded ? "사용자가 Claude 세션을 종료하거나 전환했습니다." : "원본 셸을 확인할 수 없습니다. Mac에서 같은 대화를 다시 열어주세요."
        }
        persistInterruption(id); saveExitRecoveries()
    }

    @discardableResult private func saveExitRecoveries() -> Bool {
        let values = exitRecoveries.values.compactMap { value -> SessionExitRecovery? in
            guard let session = sessions[value.session.id], session.interruption?.processEnded == true,
                  session.interruption?.needsAttention == true,
                  Date().timeIntervalSince(session.interruption?.date ?? .distantPast) < 7 * 86400 else { return nil }
            var result = value; result.session = session; return result
        }.sorted { ($0.session.interruption?.date ?? .distantPast) < ($1.session.interruption?.date ?? .distantPast) }.suffix(100)
        let notices = sessions.values.filter { $0.phase == .ended && $0.interruption?.needsAttention == true &&
            Date().timeIntervalSince($0.interruption?.date ?? .distantPast) < 7 * 86400 }.sorted { $0.lastActivity < $1.lastActivity }.suffix(100)
        do {
            try store.setValues(["interruptedSessions":String(decoding:try JSONEncoder().encode(Array(values)),as:UTF8.self),
                "interruptedSessionNotices":String(decoding:try JSONEncoder().encode(Array(notices)),as:UTF8.self)])
            return true
        }
        catch { snapshot.health.auditError = "종료된 세션의 복구 상태를 저장하지 못했습니다. \(error.localizedDescription)"; return false }
    }

    private func advanceExitRecovery(_ id: String, records: [ProcessRecord], byPID: inout [Int32: ProcessRecord]?) {
        guard let context = exitRecoveries[id], sessions[id]?.interruption?.needsAttention == true else { return }
        guard context.state.pending || context.state == .unavailable || context.state == .awaiting else { return }
        let afterLaunch = context.state == .awaiting
        if afterLaunch, Date().timeIntervalSince(context.deadline ?? .distantPast) > 120 {
            transitionExit(id, to: .review, detail: "복구 명령은 전달했지만 같은 대화의 실행을 확인하지 못했습니다. Mac의 원본 터미널을 확인해주세요.")
            persistInterruption(id); saveExitRecoveries(); return
        }
        let candidates = context.replacementProcesses(in: records, byPID: &byPID)
        if !candidates.isEmpty {
            if !afterLaunch || candidates.count != 1 || candidates.first?.agent != context.session.agent {
                // Stop scheduling synchronously, even if this foreground job
                // exits while the exact conversation lookup is suspended.
                transitionExit(id, to: .review, detail: "원본 셸에서 다른 CLI 작업이 시작되어 이전 복구 예약을 종료했습니다.")
                persistInterruption(id); saveExitRecoveries()
            }
            guard candidates.count == 1, let process = candidates.first, process.agent == context.session.agent,
                  let next = sessions[process.key], let expected = context.conversationID,
                  conversationReads.insert(id).inserted else { return }
            Task { [weak self] in
                guard let self else { return }; defer { conversationReads.remove(id) }
                let known = next.agent == .codex ? questionThreadBySession[next.id] : next.providerID
                let actual: String?
                if let known { actual = known } else { actual = await currentPTYConversation(next,records:records) }
                guard !Task.isCancelled, !remoteInputStopped, !afterLaunch || !snapshot.paused,
                      let actual, let current = sessions[next.id], current.phase != .ended,
                      exitRecoveries[id]?.state == (afterLaunch ? .awaiting : .review),
                      exitRecoveries[id]?.conversationID == expected else { return }
                guard actual.lowercased() == expected.lowercased() else {
                    if afterLaunch {
                        transitionExit(id, to: .review, detail: "원본 셸에서 다른 대화가 열렸습니다. 이전 대화의 복구 결과를 확인해주세요.")
                        persistInterruption(id); saveExitRecoveries(); publish()
                    }
                    return
                }
                sessions[id]?.interruption?.resumedSessionID = next.id
                sessions[id]?.interruption?.recoveredAt = Date()
                sessions[id]?.interruption?.resumeUncertain = false
                transitionExit(id, to: .recovered, detail: "원본 셸에서 같은 대화의 실행을 확인했습니다.")
                if afterLaunch, exitRecoveries[id]?.mayResumeAutomatically == true {
                    sessions[next.id]?.automatic = true
                    try? store.set("automatic:\(next.id)","true")
                }
                persistInterruption(id); exitRecoveries.removeValue(forKey:id)
                exitLaunchReads.removeValue(forKey:id)?.cancel(); saveExitRecoveries(); publish()
            }
            return
        }
        guard !afterLaunch, context.mayResumeAutomatically, !snapshot.paused, !remoteInputStopped else { return }
        if context.state == .unavailable {
            guard let host = ScreenHost(kind: context.session.terminal), screenConnections[host]?.enabled == true,
                  screenAdapters[host]?.restart != nil else { return }
            transitionExit(id, to: .scheduled, after: 0, detail: "연결된 원본 셸에서 같은 대화를 다시 확인합니다.")
            persistInterruption(id); saveExitRecoveries()
        }
        guard !userInputHasPriority(id), Date() >= (exitRecoveries[id]?.deadline ?? .distantPast),
              exitRecoveryTasks[id] == nil else { return }
        let token = SessionExitRecovery.Attempt(), scheduledRevision = revision
        exitRecoveryTasks[id] = token
        Task { [weak self] in
            guard let self else { return }
            defer { if exitRecoveryTasks[id] === token { exitRecoveryTasks.removeValue(forKey: id) } }
            await restartExitedSession(id, token: token, scheduledRevision: scheduledRevision)
        }
    }

    private func restartExitedSession(_ id: String, token: SessionExitRecovery.Attempt, scheduledRevision: UInt64) async {
        func owns(_ phase: SessionExitRecovery.State) -> Bool {
            exitRecoveryTasks[id] === token && exitRecoveries[id]?.state == phase
        }
        func mayLaunch() -> Bool {
            exitRecoveryTasks[id] === token && exitRecoveries[id]?.state.pending == true && exitRecoveries[id]?.mayResumeAutomatically == true && revision == scheduledRevision && !snapshot.paused && !remoteInputStopped
                && !userInputHasPriority(id) && sessions[id]?.phase == .ended
                && sessions[id]?.interruption?.needsAttention == true
        }
        guard mayLaunch(), var context = exitRecoveries[id] else { return }
        guard let host = ScreenHost(kind:context.session.terminal),
              screenConnections[host]?.enabled == true, let adapter = screenAdapters[host], let restart = adapter.restart else {
            transitionExit(id, to: .unavailable, detail: "원본 터미널이 연결되면 같은 대화를 다시 확인합니다.")
            persistInterruption(id); saveExitRecoveries(); publish(); return
        }
        func observeBusyShell(_ live: [ProcessRecord]) {
            var index: [Int32: ProcessRecord]?
            if !context.replacementProcesses(in: live, byPID: &index).isEmpty {
                advanceExitRecovery(id, records: live, byPID: &index)
            } else if context.state == .waitingForShell {
                transitionExit(id, to: .review, detail: "원본 셸이 닫혔거나 다른 작업이 계속되어 복구 예약을 종료했습니다.")
            } else {
                transitionExit(id, to: .waitingForShell, after: 30, detail: "원본 셸이 다른 작업 중입니다. 한 번 더 확인합니다.")
            }
            persistInterruption(id); saveExitRecoveries(); publish()
        }
        let scopedReader = terminalProcessReader, original = context.session
        @Sendable func reader() throws -> [ProcessRecord] { try scopedReader(original.tty, original.pid) }
        var launched = false
        do {
            let live = try await Task.detached { try reader() }.value
            guard mayLaunch() else { return }
            guard let shell = context.verifiedShell(in:live) else {
                observeBusyShell(live); return
            }
            let target = ScreenTarget(tty:context.session.tty,handle:context.session.screenHandle,jobPIDs:[shell.pid],sourcePID:shell.pid,sourceStarted:shell.started)
            let first = try await adapter.readForValidation([target], host: host).screens.first(where:{$0.tty == target.tty})?.contents
            guard mayLaunch() else { return }
            guard let first, SessionExitRecovery.emptyShellPrompt(first) else {
                exitRecoveries[id]?.deadline = Date().addingTimeInterval(30)
                sessions[id]?.interruption?.recoveryDetail = "원본 셸의 빈 입력창을 기다리고 있습니다."; publish(); return
            }
            context.conversationID = context.conversationID ?? SessionExitRecovery.conversation(in:first)
            guard let conversation=context.conversationID,UUID(uuidString:conversation) != nil else {
                transitionExit(id, to: .review, detail: "정확한 대화 ID를 확인하지 못했습니다. Mac에서 원래 대화를 선택해주세요.")
                persistInterruption(id); saveExitRecoveries(); publish(); return
            }
            let command:String,launchContext:CodexCLIContext?
            if context.session.agent == .codex {
                if context.codexLaunch == nil,let pending=exitLaunchReads[id] {
                    context.codexLaunch=await pending.value
                    guard mayLaunch() else{return}
                }
                guard let saved=context.codexLaunch else {
                    transitionExit(id, to: .review, detail: "원래 Codex의 로그인 홈을 확인하지 못했습니다. 원본 로그인 홈에서 같은 대화를 다시 열어주세요.")
                    persistInterruption(id);saveExitRecoveries();publish();return
                }
                let official=try await Task.detached(priority:.utility) {try saved.officialContext()}.value
                guard mayLaunch() else{return}
                command=SessionExitRecovery.commandLine(try official.terminalInvocation(["resume",conversation,CodexCapacityStop.resumeText]).map(HookInstaller.quote).joined(separator:" "), for: shell)
                launchContext=official
            } else {
                guard let planned = context.command else {
                    transitionExit(id, to: .review, detail: "원래 CLI의 실행 명령을 확인하지 못했습니다. 같은 셸에서 다시 열어주세요.")
                    persistInterruption(id); saveExitRecoveries(); publish(); return
                }
                command=planned;launchContext=nil
            }
            try await Task.sleep(for:.seconds(1))
            guard mayLaunch() else { return }
            let fresh = try await Task.detached { try reader() }.value
            guard mayLaunch() else { return }
            guard context.verifiedShell(in:fresh) != nil else { observeBusyShell(fresh); return }
            let screen = try await adapter.readForValidation([target], host: host).screens.first(where:{$0.tty == target.tty})?.contents
            guard mayLaunch() else { return }
            guard screen == first else { exitRecoveries[id]?.deadline = Date().addingTimeInterval(30); return }
            context.attempts += 1; exitRecoveries[id] = context
            sessions[id]?.interruption?.resumeUncertain = true
            transitionExit(id, to: .launching, after: 0, detail: "원본 터미널에서 같은 대화를 여는 중입니다.")
            guard persistInterruption(id), saveExitRecoveries() else { transitionExit(id, to: .review); return }
            let event = AuditEvent(sessionID:id,summary:"오류 종료 · 같은 대화 복구",outcome:"복구 명령 전달 · 결과 미확인",source:host.title,context:AuditContext(session:context.session))
            guard log(event) else { transitionExit(id, to: .review); return }
            publish()
            launched = true
            let expected = context
            let delivery = try await adapter.restartInput(host) {
                let live = try reader()
                guard expected.verifiedShell(in: live)?.key == shell.key else {
                    throw SessionExitRecovery.OriginalShellChanged(records: live)
                }
                try launchContext?.verifyUnchanged()
                guard token.mayWrite else { return .inputHeld }
                return try restart(target,first,command)
            }
            guard owns(.launching) else { return }
            if delivery == .sent {
                transitionExit(id, to: .awaiting, after: 0, detail: "같은 대화의 실행을 확인하고 있습니다. 복구 명령은 다시 보내지 않습니다.")
            } else {
                let delays = recoveryDelays(for: sessions[id]?.interruption?.kind ?? .transport)
                let delay = delays.isEmpty ? 30 : delays[min(context.attempts - 1, delays.count - 1)]
                sessions[id]?.interruption?.resumeUncertain = false
                if exitRecoveries[id]?.automaticCancelled == true {
                    transitionExit(id, to: .cancelled, detail: "같은 대화의 자동 복구를 취소했습니다.")
                } else {
                    transitionExit(id, to: .scheduled, after: delay, detail: "복구 명령이 전달되지 않았습니다. 원본 셸을 다시 확인합니다.")
                }
            }
        } catch {
            guard launched ? owns(.launching) : mayLaunch() else { return }
            if let changed = error as? SessionExitRecovery.OriginalShellChanged {
                sessions[id]?.interruption?.resumeUncertain = false
                if exitRecoveries[id]?.automaticCancelled == true {
                    transitionExit(id, to: .cancelled, detail: "같은 대화의 자동 복구를 취소했습니다.")
                    persistInterruption(id); saveExitRecoveries(); publish()
                } else {
                    transitionExit(id, to: .scheduled)
                    observeBusyShell(changed.records)
                }
                return
            }
            let rejected = error as? AutomationIPC.InputNotStarted
            if rejected != nil, launched {
                sessions[id]?.interruption?.resumeUncertain = false
                exitRecoveries[id]?.attempts = max(0, context.attempts - 1)
            }
            let uncertain = sessions[id]?.interruption?.resumeUncertain == true
            if !uncertain && exitRecoveries[id]?.automaticCancelled == true {
                transitionExit(id, to: .cancelled, detail: "같은 대화의 자동 복구를 취소했습니다.")
            } else {
                transitionExit(id, to: uncertain ? .review : .scheduled, after: uncertain ? nil : rejected?.reason == .busy ? 1 : 30, detail: uncertain ? "복구 입력의 결과를 확인하지 못했습니다. 같은 명령을 다시 보내지 않습니다." : "원본 터미널 연결을 다시 확인합니다. \(error.localizedDescription)")
            }
        }
        persistInterruption(id); saveExitRecoveries(); publish()
    }

    public func cancelCapacityResume(_ id: String) {
        if let state = exitRecoveries[id]?.state, state.pending || state == .unavailable {
            transitionExit(id, to: .cancelled, detail: "같은 대화의 자동 복구를 취소했습니다.")
            persistInterruption(id); saveExitRecoveries(); publish(); return
        }
        guard let state = capacityStates[id], state.phase == .waiting || state.phase == .unavailable else { return }
        capacityStates[id]?.phase = .cancelled; capacityStates[id]?.scheduledID = nil
        sessions[id]?.interruption?.resumeSubmissionCancelled = true
        if state.stop.continuationText == CodexCapacityStop.goalResumeText {
            sessions[id]?.interruption?.resumeStop = state.stop
            sessions[id]?.interruption?.resumeTurnIdentity = state.turnIdentity
        }
        persistInterruption(id)
        publish()
    }

    // MARK: Independent mouse activity

    public func setMouseActivity(_ enabled: Bool) throws {
        try store.set("mouseActivity", enabled ? "true" : "false")
        mouseActivity.setEnabled(enabled)
        snapshot.mouseActivity = mouseActivity.status
        if enabled { startMouseActivityPolling() }
        else {
            mouseActivityTask?.cancel(); mouseActivityTask = nil
        }
    }

    private func startMouseActivityPolling() {
        guard mouseActivityTask == nil, pollTask != nil, mouseActivity.nextEvaluationDelay != nil else { return }
        mouseActivityTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                self.evaluateMouseActivity()
                guard let delay = self.mouseActivity.nextEvaluationDelay else { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    public func requestMouseActivityPermission() {
        _ = mouseActivity.requestPermission()
        snapshot.mouseActivity = mouseActivity.status
    }

    public func evaluateMouseActivity() {
        mouseActivity.evaluate()
        if snapshot.mouseActivity != mouseActivity.status { snapshot.mouseActivity = mouseActivity.status }
    }

    // MARK: Keeping the Mac awake with the lid closed

    static let keepAwakeOff = "꺼져 있습니다. 덮개를 닫으면 평소처럼 잠듭니다."
    static let keepAwakeChecking = "관리자 권한 규칙을 확인하고 있습니다."

    /// Turning it on installs the sudo rule first when it is missing, which asks for an administrator password.
    public func setKeepAwake(_ enabled: Bool) async throws {
        if enabled {
            let control = powerControl
            if !(await Task.detached(priority: .userInitiated) { control.ruleInstalled() }.value) {
                try await Task.detached(priority: .userInitiated) { try control.installRule() }.value
                guard await Task.detached(priority: .userInitiated, operation: { control.ruleInstalled() }).value else {
                    throw AppError.message("권한 규칙을 설치했지만 확인하지 못했습니다. 다시 시도해주세요.")
                }
            }
            keepAwakeRule = true
        }
        try store.set("keepAwake", enabled ? "true" : "false")
        keepAwakeEnabled = enabled
        keepAwakeFailure = nil; keepAwakeRetryAfter = .distantPast
        keepAwakeSignal.notify()
        await evaluateKeepAwake()
    }

    /// Turns the setting off and releases a hold first, then removes the rule with an administrator password.
    public func removeKeepAwakeRule() async throws {
        if keepAwakeEnabled { try await setKeepAwake(false) }
        guard !keepAwakeSwitch.owned else { throw AppError.message("잠자기 금지를 먼저 해제하지 못했습니다. 잠시 후 다시 시도해주세요.") }
        let control = powerControl
        try await Task.detached(priority: .userInitiated) { try control.removeRule() }.value
        keepAwakeRule = nil
        keepAwakeSignal.notify()
        await evaluateKeepAwake()
    }

    /// The keep-awake timer calls this every few seconds, and changes that affect it call it at once.
    /// A call during a check waits for one more pass, so it returns with its change applied.
    public func evaluateKeepAwake() async {
        if keepAwakeEvaluating {
            keepAwakeAgain = true
            await withCheckedContinuation { keepAwakeWaiters.append($0) }
            return
        }
        keepAwakeEvaluating = true
        repeat {
            keepAwakeAgain = false
            await evaluateKeepAwakeOnce(at: keepAwakeClock())
        } while keepAwakeAgain
        keepAwakeEvaluating = false
        let waiters = keepAwakeWaiters
        keepAwakeWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func evaluateKeepAwakeOnce(at now: Date) async {
        guard !keepAwakeStopped else { return }
        guard keepAwakeEnabled || keepAwakeSwitch.owned else {
            // Off with nothing held: macOS sleep is neither read nor changed.
            setKeepAwakeActivity(false)
            setKeepAwakeStatus(KeepAwakeStatus(phase: .off, detail: Self.keepAwakeOff, enabled: false, ruleFile: powerControl.ruleFile()))
            return
        }
        // The app's hold is independent of session discovery and approval state.
        // `sudo -n -l` runs only after turning it on or after a failed change, never on every pass.
        if keepAwakeRule == nil, now >= keepAwakeRetryAfter {
            let control = powerControl
            keepAwakeRule = await Task.detached(priority: .utility) { control.ruleInstalled() }.value
            guard !keepAwakeStopped else { return }
        }
        var reading = powerControl.read()
        let working = KeepAwake.working(snapshot.sessions, paused: snapshot.paused).count
        let blocked = keepAwakeBlock(reading, at: now)
        let wanted = keepAwakeEnabled && keepAwakeRule == true && blocked == nil
        let owned = keepAwakeSwitch.owned
        if owned && reading.sleepDisabled { keepAwakeSwitch.heartbeat() }
        if keepAwakeRule != nil, now >= keepAwakeRetryAfter {
            let floor = keepAwakeBatteryFloor
            if !reading.sleepDisabled {
                if wanted { _ = await changeKeepAwake(at: now) { try await $0.hold(floor: floor) } }
                else if owned { await keepAwakeSwitch.forget() }
            } else if owned {
                if wanted { _ = await changeKeepAwake(at: now) { try await $0.keepWatching(floor: floor) } }
                else { _ = await changeKeepAwake(at: now) { try await $0.release() } }
            }
            reading = powerControl.read()
        }
        guard !keepAwakeStopped else {setKeepAwakeActivity(false);return}
        let holding = keepAwakeSwitch.owned && reading.sleepDisabled
        setKeepAwakeActivity(keepAwakeEnabled && blocked == nil && reading.sleepDisabled)
        setKeepAwakeStatus(keepAwakeStatus(reading, holding: holding, working: working, blocked: blocked))
    }

    private func changeKeepAwake<T: Sendable>(at now: Date, _ change: @escaping @Sendable (KeepAwakeSwitch) async throws -> T) async -> T? {
        do {
            let value = try await change(keepAwakeSwitch)
            keepAwakeFailure = nil
            return value
        } catch {
            keepAwakeFailure = error.localizedDescription
            keepAwakeRetryAfter = now.addingTimeInterval(keepAwakeRetryDelay)
            keepAwakeRule = nil
            return nil
        }
    }

    private func keepAwakeBlock(_ reading: PowerReading, at now: Date) -> KeepAwakeStatus.Phase? {
        if reading.onBattery, let percent = reading.batteryPercent, percent <= keepAwakeBatteryFloor { return .lowBattery }
        if reading.thermal == .serious || reading.thermal == .critical {
            keepAwakeCoolUntil = now.addingTimeInterval(keepAwakeCoolDown)
            return .hot
        }
        if let until = keepAwakeCoolUntil, now < until { return .hot }
        keepAwakeCoolUntil = nil
        return nil
    }

    private func keepAwakeStatus(_ reading: PowerReading, holding: Bool, working: Int, blocked: KeepAwakeStatus.Phase?) -> KeepAwakeStatus {
        let ruleFile = powerControl.ruleFile()
        func status(_ phase: KeepAwakeStatus.Phase, _ detail: String) -> KeepAwakeStatus {
            KeepAwakeStatus(phase: phase, detail: detail, enabled: keepAwakeEnabled, ruleFile: ruleFile, working: working,
                lidClosed:reading.lidClosed,screenLocked:reading.screenLocked,idleDisplaySleepPrevented:keepAwakeActivity != nil)
        }
        if !keepAwakeEnabled { return holding ? status(.holding, "끄는 중입니다. 잠자기 금지를 해제하고 있습니다.") : status(.off, Self.keepAwakeOff) }
        if let failure = keepAwakeFailure { return status(.failed, "잠자기 설정을 바꾸지 못했습니다. 잠시 후 다시 시도합니다. \(failure)") }
        if keepAwakeRule == nil { return status(.checking, Self.keepAwakeChecking) }
        if keepAwakeRule == false { return status(.setup, "관리자 권한 규칙이 없습니다. 끄고 다시 켜면 관리자 암호를 받아 설치합니다.") }
        if reading.sleepDisabled && !holding { return status(.external, "macOS 잠자기 금지가 이미 켜져 있습니다. 직접 켠 설정은 AutoApprove가 바꾸지 않습니다.") }
        if blocked == .lowBattery { return status(.lowBattery, "배터리가 \(keepAwakeBatteryFloor)% 이하라 평소처럼 잠듭니다. 전원을 연결하면 다시 켭니다.") }
        if blocked == .hot { return status(.hot, "Mac이 뜨거워 평소처럼 잠듭니다. 식은 뒤 5분이 지나면 다시 켭니다.") }
        if holding {
            return status(.holding, reading.screenLocked == true ? "앱이 켜진 동안 계속 작업 중 · 화면은 잠겨 있습니다." : "앱이 켜진 동안 잠자기·자동 화면 꺼짐을 방지하고 있습니다.")
        }
        return status(.ready, "앱이 켜진 동안 계속 작업할 수 있도록 잠자기 유지를 준비합니다.")
    }

    private func setKeepAwakeStatus(_ status: KeepAwakeStatus) {
        if snapshot.keepAwake != status { snapshot.keepAwake = status }
    }

    /// While it holds, App Nap must not slow the checks that answer approvals behind a closed lid.
    private func setKeepAwakeActivity(_ on: Bool) {
        if on, keepAwakeActivity == nil {
            keepAwakeActivity = powerControl.activity.begin()
        } else if !on, let activity = keepAwakeActivity {
            powerControl.activity.end(activity); keepAwakeActivity = nil
        }
    }

    private func projectCapacityResumes() {
        var ids = projectedCapacityResumeIDs
        ids.formUnion(capacityStates.keys)
        ids.formUnion(exitRecoveries.keys)
        for id in ids {
            guard sessions[id] != nil else {
                projectedCapacityResumeIDs.remove(id)
                continue
            }
            let presented = capacityResumeProjection(for: id)
            if sessions[id]?.capacityResume != presented { sessions[id]?.capacityResume = presented }
            if presented == nil { projectedCapacityResumeIDs.remove(id) }
            else { projectedCapacityResumeIDs.insert(id) }
        }
    }

    private func capacityResumeProjection(for id: String) -> CapacityResume? {
        if let state = capacityStates[id], sessions[id]?.phase != .ended {
            let phase: CapacityResume.Phase
            switch state.phase {
            case .waiting: phase = snapshot.paused ? .paused : .scheduled
            case .sending: phase = .sending
            case .sent: phase = .awaiting
            case .unavailable: phase = .unavailable
            case .review: phase = .review
            case .cancelled: phase = .cancelled
            }
            var presented = CapacityResume(phase: phase, attempt: state.attempt, limit: 0,
                deadline: phase == .scheduled ? state.deadline : nil, message: state.stop.continuationText)
            presented.reason = state.stop.kind.title
            return presented
        }
        if let recovery = exitRecoveries[id], sessions[id]?.phase == .ended,
           sessions[id]?.interruption?.needsAttention == true, recovery.state != .ready {
            let phase = snapshot.paused && recovery.state.pending ? CapacityResume.Phase.paused :
                CapacityResume.Phase(rawValue: sessions[id]?.interruption?.recoveryStatus ?? recovery.state.status) ?? .review
            var presented = CapacityResume(phase: phase, attempt: max(1, recovery.attempts), limit: 0,
                deadline: phase == .scheduled ? recovery.deadline : nil)
            presented.reason = sessions[id]?.interruption?.kind.title
            return presented
        }
        return nil
    }

    private func retryUnsentApproval(_ id: String, dispatchID: UUID, generation: String, delivery: TerminalDelivery?) {
        let failure: String
        switch delivery {
        case .missingTarget: failure = "원래 탭을 찾을 수 없습니다."
        case .agentMissing: failure = "원래 CLI 프로세스를 확인할 수 없습니다."
        case .screenChanged: failure = "승인창 원문이 일치하지 않습니다."
        case .inputHeld: failure = "원래 탭에서 사용자 입력이 감지되었습니다."
        case nil: failure = "터미널 연결이 사용 중입니다."
        case .sent: return
        }
        guard let state = screens[id], state.generation == generation, state.dispatchID == dispatchID else {
            if let released = releaseAgyReservation(sessionID: id, dispatchID: dispatchID),
               let newer = screens[id], newer.prompt.requestIdentity == released,
               newer.dispatchID == nil, !hasAgyReservation(sessionID: id, requestIdentity: released) {
                screens[id]?.attempted = false
                screens[id]?.reviewDetail = nil
                if newer.isCurrent { scheduleScreenApproval(id) }
            }
            return
        }
        // Host contention is independent of a dialog mismatch. Neither budget
        // is spent while simply waiting for the user to finish typing.
        let busy = delivery == .inputHeld || delivery == nil
        let previous = busy ? state.dispatchDeferrals : state.validationFailures
        if busy { screens[id]?.dispatchDeferrals += 1 }
        else { screens[id]?.validationFailures += 1 }
        if previous + 1 >= Self.maxUnsentAttempts {
            finalizeAgyReservation(sessionID: id, dispatchID: dispatchID, delivered: false)
            requireApprovalReview(id, dispatchID: dispatchID, generation: generation, requestIdentity: state.prompt.requestIdentity,
                detail: "승인 입력을 5회 전달하지 못했습니다. " + failure + " 터미널에서 확인해주세요.")
            return
        }
        _ = releaseAgyReservation(sessionID: id, dispatchID: dispatchID)
        screens[id]?.dispatchID = nil
        if delivery == .inputHeld, sessions[id]?.terminal == .terminal {
            heldTerminalInputs[id] = (generation, .now + .seconds(8))
        }
        let delay = min(busy ? 8.0 : 4.0, (busy ? 1.5 : 0.25) * pow(2, Double(previous)))
        screens[id]?.retryAfter = Date().addingTimeInterval(delay)
        screens[id]?.attempted = false
        screens[id]?.reviewDetail = nil
        if state.isCurrent {
            sessions[id]?.pendingInTerminal = false
            sessions[id]?.activityDetail = failure
        }
    }

    private func requireApprovalReview(_ id: String, dispatchID: UUID, generation: String, requestIdentity: String, detail: String) {
        guard let state = screens[id], state.generation == generation, state.dispatchID == dispatchID,
              state.prompt.requestIdentity == requestIdentity else { return }
        screens[id]?.reviewDetail = detail
        guard state.isCurrent, sessions[id]?.phase == .approval else { return }
        sessions[id]?.pendingInTerminal = true
        sessions[id]?.activityDetail = detail
    }

    private func autoApproveThread(for session: AgentSession, home: String) async -> String? {
        guard groupStatusIdentities[session.id]?.matches(session, home: home) != false,
              groupMCPIdentity(for: session, home: nil).map({ $0.home == home }) != false else { return nil }
        let mcp = groupMCPIdentity(for: session, home: nil)?.conversationID?.uuidString.lowercased()
        let id: String
        switch fencedCodexThreadBinding(for: session) {
        case .bound(let thread):
            guard mcp == nil || mcp == thread else { return nil }
            id = thread
        case .unbound:
            // A daemon-backed tab can have a verified live conversation without
            // a saved approval binding. Never open /status or guess by folder.
            if let mcp { id = mcp }
            else {
                guard let row = try? await readSessionGroupSessions(runtimeID: session.id, reconcile: false).first,
                      !row.providerIdentityAmbiguous, row.providerHome == home,
                      let thread = row.conversationID else { return nil }
                id = thread.lowercased()
            }
        case .conflicted: return nil
        }
        guard let uuid = UUID(uuidString: id), invalidatedGroupConversationIDs[session.id]?.contains(uuid) != true else { return nil }
        return id
    }

    /// A second MCP request can replace the first without a single working
    /// frame. Only retire the first receipt after the owning server proves the
    /// transition. The normal scheduler still checks the current screen, policy,
    /// user input and original foreground process before any new dispatch.
    private func observeNextAutoApproveCall(_ original: AgentSession, dispatchID: UUID, generation: String,
                                            requestIdentity: String, dispatchedAt: Date, deliveredAt: Date,
                                            epoch: UInt64) async {
        let id = original.id
        guard original.agent == .codex, let verify = codexQueue.nextAutoApproveCall,
              usesLiveDiagnosticTargets || !codexQueue.isLiveFencedApprovalCheck,
              let state = screens[id], state.dispatchID == dispatchID,
              let permission = AutoApproveToolPermission(state.prompt),
              !CodexChildApprovalNavigation.requiresNavigation(state.raw) else { return }
        let dialog = state.prompt.identity
        func stillPending() -> Bool {
            guard !Task.isCancelled, automationRuntime.epoch(id) == epoch, !remoteInputStopped, !snapshot.paused,
                  !automationNeedsFreshScreen.contains(id), !hasOSPermissionWait(id), !automaticInputBusy(id),
                  let session = sessions[id], session.automatic, session.phase == .approval, !session.pendingInTerminal,
                  session.agent == .codex, session.pid == original.pid, session.started == original.started, session.tty == original.tty,
                  session.cwd == original.cwd, session.channel == original.channel, session.screenHandle == original.screenHandle,
                  session.bridgeID == original.bridgeID, session.terminalID == original.terminalID,
                  let current = screens[id], current.isCurrent, current.attempted, current.dispatchID == dispatchID,
                  current.generation == generation, current.reviewDetail == nil, current.prompt.identity == dialog,
                  current.prompt.requestIdentity == requestIdentity, !CodexChildApprovalNavigation.requiresNavigation(current.raw),
                  let observed = screenObservedAt[id], observed > deliveredAt, Date().timeIntervalSince(observed) < 2,
                  groupHookRisk[id] == nil, screenApprovalRisk(current.prompt, agent: .codex, cwd: session.cwd) == nil else { return false }
            return true
        }
        let delay = max(0, 1.5 - Date().timeIntervalSince(deliveredAt))
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard stillPending(), var target = try? await questionTransport.queueHome(original), target.queueAvailable,
              let session = sessions[id], let thread = await autoApproveThread(for: session, home: target.home),
              target.threadID.isEmpty || target.threadID.lowercased() == thread, stillPending() else { return }
        target.threadID = thread
        guard let next = try? await verify(target, original.cwd, permission, dispatchedAt),
              !next.isEmpty, next != state.autoApproveItemID, let live = sessions[id],
              await autoApproveThread(for: live, home: target.home) == thread, stillPending(),
              let latest = screens[id] else { return }
        screens[id] = ScreenState(raw: latest.raw, prompt: latest.prompt, generation: generation,
            autoApproveItemID: next)
        scheduleScreenApproval(id)
    }

    private func watchDeliveredApproval(_ id: String, dispatchID: UUID, generation: String, requestIdentity: String,
                                        dispatchedAt: Date) {
        let deliveredAt = Date()
        let original = sessions[id], adapter = screenAdapters[.terminal], reader = singleProcessReader
        automationRuntime.launch(id) { [weak self] epoch in
            // Repeated tool permissions can have exactly the same text
            // after a brief real turn. Normal 1–2 s polling can miss that turn.
            // Observe only after a definite write, on the same original tab,
            // with a strict four-read/1.25 s start budget. No input is replayed.
            if let original, original.terminal == .terminal, let adapter, let validation = adapter.validationScreens {
                let target=ScreenTarget(tty:original.tty,handle:original.screenHandle,sourcePID:original.pid,sourceStarted:original.started)
                for delay:UInt64 in [0,60_000_000,140_000_000,300_000_000] {
                    do {if delay>0 {try await Task.sleep(nanoseconds:delay)}} catch {return}
                    guard let self,!Task.isCancelled,self.automationRuntime.epoch(id)==epoch,
                          !self.remoteInputStopped,!self.snapshot.paused,self.sessions[id]?.automatic == true,
                          self.screens[id]?.dispatchID==dispatchID,self.screens[id]?.generation==generation,
                          self.screens[id]?.prompt.requestIdentity==requestIdentity else {return}
                    guard Date().timeIntervalSince(deliveredAt)<1.25 else {break}
                    let observed: (Date, String, ScreenAnalysis)?
                    do {
                        // Queue behind an in-flight monitor or input instead of dropping
                        // all subsequent observations on the first occupied host slot.
                        observed = try await adapter.isolatedRead(.terminal) {
                            guard Date().timeIntervalSince(deliveredAt) < 1.25 else { return nil }
                            let live = try reader(original.pid)
                            guard live.contains(where: { $0.pid == original.pid && $0.started == original.started &&
                                $0.agent == original.agent && "/dev/" + $0.tty == original.tty && $0.isForeground }) else { return nil }
                            let started = Date()
                            guard started.timeIntervalSince(deliveredAt) < 1.25 else { return nil }
                            let snapshot = try validation([target])
                            guard snapshot.failures.isEmpty, snapshot.screens.count == 1,
                                  let frame = snapshot.screens.first, frame.tty == target.tty else { return nil }
                            return (started, frame.contents, ScreenAnalysis(raw: frame.contents, agent: original.agent))
                        }
                    } catch {
                        let reason = (error as? AutomationIPC.ReadNotStarted)?.reason ?? (error as? AutomationIPC.Failure)
                        if reason == .busy || reason == .timeout || TerminalAppleEvents.isTransientReadFailure(error) { continue }
                        break
                    }
                    guard !Task.isCancelled,self.automationRuntime.epoch(id)==epoch,!self.remoteInputStopped,
                          !self.snapshot.paused,self.sessions[id]?.automatic == true,
                          self.sessions[id]?.pid==original.pid,self.sessions[id]?.started==original.started,
                          self.sessions[id]?.tty==original.tty,self.sessions[id]?.channel==original.channel,
                          self.sessions[id]?.screenHandle == original.screenHandle,
                          self.screens[id]?.dispatchID==dispatchID,self.screens[id]?.generation==generation,
                          self.screens[id]?.prompt.requestIdentity == requestIdentity else {return}
                    if let (started, raw, analysis) = observed, analysis.prompt == nil,
                       analysis.request == nil, analysis.fencedCodexPrompt == nil, analysis.activity.phase == .working,
                       (self.remoteObservedScreens[id]?.observedAt ?? .distantPast) <= started {
                        self.receiveScreen(sessionID:id,raw:raw,generation:generation,source:original.channel,at:started,
                            precomputed:analysis,screenContentsUnchanged:false)
                        return
                    }
                }
            }
            if let original {
                await self?.observeNextAutoApproveCall(original, dispatchID: dispatchID, generation: generation,
                    requestIdentity: requestIdentity, dispatchedAt: dispatchedAt, deliveredAt: deliveredAt, epoch: epoch)
            }
            let remaining=max(0,8-Date().timeIntervalSince(deliveredAt))
            do {try await Task.sleep(nanoseconds:UInt64(remaining*1_000_000_000))} catch {return}
            guard let self, let state = self.screens[id], state.dispatchID == dispatchID,
                  state.generation == generation, state.prompt.requestIdentity == requestIdentity else { return }
            let hasRecentObservation = state.isCurrent && self.screenObservedAt[id].map {
                $0 > deliveredAt && Date().timeIntervalSince($0) < 6
            } == true
            let detail = hasRecentObservation
                ? "승인 입력을 전달했지만 같은 요청이 계속 표시됩니다. 터미널에서 입력 상태를 확인해주세요."
                : "승인 입력을 전달한 뒤 최신 화면을 확인하지 못했습니다. 원래 터미널에서 처리 결과를 확인해주세요."
            self.requireApprovalReview(id, dispatchID: dispatchID, generation: generation, requestIdentity: requestIdentity, detail: detail)
            self.log(AuditEvent(sessionID: id, summary: "승인 입력 후 처리 결과 확인 필요", outcome: detail, source: "승인 결과 확인"))
            self.publish()
        }
    }

    private func watchApprovalAcknowledgement(_ actionID: String) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, let action = self.pendingActions.removeValue(forKey: actionID) else { return }
            self.releaseAgyVSCodePermit(actionID: actionID)
            self.finalizeAgyReservation(sessionID: action.sessionID, dispatchID: action.dispatchID, delivered: false)
            self.requireApprovalReview(action.sessionID, dispatchID: action.dispatchID, generation: action.generation, requestIdentity: action.requestIdentity,
                detail: "VS Code의 승인 입력 전달 확인이 8초 안에 오지 않았습니다. 터미널에서 입력 상태를 확인해주세요.")
            var event = action.event
            event.outcome = "전달 확인 시간 초과 · 터미널 확인 필요"
            self.log(event)
            self.scheduleScreenApproval(action.sessionID)
            self.publish()
        }
    }

    public func codexApprovalConversations(sessionID: String) async throws -> [CodexQueueConversation] {
        guard let session = sessions[sessionID], session.agent == .codex, session.phase != .ended else { throw AppError.message("실행 중인 Codex 세션을 선택해주세요.") }
        let target = try await questionTransport.queueHome(session)
        try validateCodexQueueSession(session, threadID: nil)
        let choices = try await Task.detached { try CodexSubagentApprovals.roots(target: target, cwd: session.cwd) }.value
        try validateCodexQueueSession(session, threadID: nil)
        return choices
    }
    public func connectCurrentCodexApprovals(sessionID: String) async throws {
        guard let session = sessions[sessionID], session.agent == .codex, session.phase != .ended else { throw AppError.message("실행 중인 Codex 세션을 선택해주세요.") }
        if session.codexApprovalBinding != nil || codexDirectories[sessionID]?.retired == true ||
            store.value("codexApprovalBinding:" + sessionID) == "" { return }
        let thread: String
        var matchedName: String?
        if let known = questionThreadBySession[sessionID] { thread = known }
        else {
            do { thread = try await questionTransport.prepareMessage(session).threadID }
            catch {
                guard let match = try await currentNamedConversation(session) else {
                    throw AppError.message("현재 세션의 대화를 확인하지 못했습니다. 대화 연결 확인에서 선택해주세요.")
                }
                thread = match.id
                matchedName = match.name
            }
        }
        try validateCodexQueueSession(session, threadID: thread)
        if let matchedName {
            guard CodexProfileConversationBinding.terminalName(sessions[sessionID]?.terminalTitle, cwd: session.cwd) == matchedName else { throw AppError.message("현재 세션의 대화가 바뀌었습니다.") }
        }
        try await connectCodexApprovals(sessionID: sessionID, threadID: thread, discovered: true, observing: true)
    }
    private func subagentGoalTarget(_ session:AgentSession,root:String) async throws ->CodexReplyTarget {
        guard session.agent == .codex,session.phase != .ended,session.codexApprovalBinding?.threadID==root else {throw AppError.message("연결된 부모 대화를 다시 확인해주세요.")}
        let target=try await questionTransport.prepareQueue(session,root)
        try validateCodexQueueSession(session,threadID:root)
        guard target.threadID==root,target.queueAvailable,sessions[session.id]?.codexApprovalBinding?.threadID==root else {throw AppError.message("서브에이전트의 연결 서버가 바뀌었습니다.")}
        return target
    }

    public func readCodexSubagentGoal(sessionID:String,childID:String) async throws ->CodexSubagentGoal {
        guard let session=sessions[sessionID],let root=session.codexApprovalBinding?.threadID else {throw AppError.message("부모 대화에 연결한 뒤 Goal을 확인해주세요.")}
        let target=try await subagentGoalTarget(session,root:root)
        let result:CodexSubagentGoal
        do {result=try await codexSubagentGoals.read(target,session.cwd,childID)}
        catch let error as RemoteHTTPError where error.diagnostics?["rpcCode"]=="-32601" {throw AppError.message("이 연결 서버는 서브에이전트 Goal 관리를 지원하지 않습니다. 지원하는 관리형 서버 연결이 필요합니다.")}
        catch let error as CodexControlRPCError where error.reason=="managed child goal control is unavailable" {throw AppError.message("이 연결 서버에서 서브에이전트 Goal 관리가 활성화되지 않았습니다.")}
        let fresh=try await subagentGoalTarget(session,root:root)
        guard fresh.home==target.home,result.rootThreadID==root,result.threadID==childID else {throw AppError.message("서브에이전트의 연결이 바뀌었습니다. 다시 확인해주세요.")}
        return result
    }

    private func scheduleGoalIntentRecovery() {
        guard goalRecoveryTask==nil,Date()>=nextGoalRecovery else{return}
        nextGoalRecovery=Date().addingTimeInterval(30)
        goalRecoveryTask=Task { [weak self] in
            await self?.recoverCodexGoalIntents()
            self?.goalRecoveryTask=nil
        }
    }

    /// Reconcile desired state, never blindly replay an old command or SQL receipt.
    private func goalRecoveryHomes(_ intent:CodexSubagentGoalReceipt.Intent,currentHome:String)throws->[String]? {
        guard let instance=intent.expected.goal?.instanceID else{return nil}
        let original=try CodexAccountTransitionTarget.canonicalHome(intent.home)
        if let homes=try CodexMigrationJournal(store:store).goalMigrationHomes(threadID:intent.expected.threadID,goalID:instance,currentHome:currentHome) {
            guard homes.contains(original) else{return nil}
            return Set(homes+[intent.home,currentHome]).sorted()
        }
        guard try CodexAccountTransitionTarget.canonicalHome(currentHome)==original else{return nil}
        return Set([intent.home,currentHome]).sorted()
    }
    public func recoverCodexGoalIntents() async {
        guard !recoveringGoalIntents,!remoteInputStopped,!snapshot.paused else{return}
        recoveringGoalIntents=true;defer{recoveringGoalIntents=false}
        guard let ledger=try? CodexSubagentGoalActionStore(path:paths.directory.appendingPathComponent("subagent-goal-actions.sqlite").path),
              let pending=try? ledger.pendingIntents() else{return}
        for var receipt in pending {
            guard !Task.isCancelled,!remoteInputStopped,!snapshot.paused else{return}
            guard let intent=receipt.intent else{continue}
            guard (try? ledger.isLatestIntent(receipt.requestID)) == true else {
                receipt.phase = .notStarted;receipt.detail="더 최근 Goal 요청이 있어 이전 요청의 복구를 종료했습니다."
                try? ledger.finish(receipt);continue
            }
            let candidates=sessions.values.filter{$0.agent == .codex && $0.phase != .ended && $0.codexApprovalBinding?.threadID==intent.expected.rootThreadID}
            for session in candidates {
                let key=intent.home+"\u{0}"+intent.expected.threadID
                guard !changingGoalThreads.contains(key),!changingGoals.contains(session.id),!automaticInputBusy(session.id),
                      !userInputHasPriority(session.id),
                      !remoteInputSessions.contains(session.id),!codexAccountInputHeld(session.id),!codexAccountContinuationHeld(session.id) else{continue}
                changingGoalThreads.insert(key);changingGoals.insert(session.id)
                defer{changingGoalThreads.remove(key);changingGoals.remove(session.id)}
                do {
                    let target=try await subagentGoalTarget(session,root:intent.expected.rootThreadID)
                    guard let homes=try goalRecoveryHomes(intent,currentHome:target.home) else{continue}
                    guard try ledger.isLatestIntent(receipt.requestID,homes:homes) else {
                        receipt.phase = .notStarted;receipt.detail="이동한 로그인 홈에 더 최근 Goal 요청이 있어 이전 복구를 종료했습니다."
                        try ledger.finish(receipt);break
                    }
                    let targetKey=target.home+"\u{0}"+intent.expected.threadID
                    guard targetKey==key || !changingGoalThreads.contains(targetKey) else{continue}
                    if targetKey != key {changingGoalThreads.insert(targetKey)}
                    defer{if targetKey != key {changingGoalThreads.remove(targetKey)}}
                    let current=try await codexSubagentGoals.read(target,session.cwd,intent.expected.threadID)
                    guard CodexGoalIntentRecovery.sameGoal(intent.expected,current) else {
                        receipt.phase = .notStarted;receipt.detail="원래 Goal이 교체되거나 변경되어 자동 복구를 종료했습니다."
                        try ledger.finish(receipt);break
                    }
                    let recoveryID=receipt.requestID
                    let authorize:@Sendable () async throws ->Void = {[self] in
                        try Task.checkCancellation()
                        let fresh=try await self.subagentGoalTarget(session,root:intent.expected.rootThreadID)
                        try await MainActor.run {
                        guard !self.remoteInputStopped,!self.snapshot.paused,fresh.home==target.home,
                              !self.automaticInputBusy(session.id),!self.remoteInputSessions.contains(session.id),
                              !self.remoteUserInputHasPriority(session.id),!self.nativeUserInputHasPriority(session.id),
                              !self.codexAccountInputHeld(session.id),!self.codexAccountContinuationHeld(session.id),
                              let currentHomes=try self.goalRecoveryHomes(intent,currentHome:fresh.home),
                              try ledger.isLatestIntent(recoveryID,homes:currentHomes) else{throw CancellationError()}
                        }
                    }
                    try await authorize()
                    let result:CodexSubagentGoal
                    if current.goal?.status==CodexGoalIntentRecovery.desired(intent.action) {
                        if let settle=codexSubagentGoals.settleRecovered {result=try await settle(target,session.cwd,current,authorize)}
                        else{result=current}
                    } else {
                        guard intent.action != .wait else{continue}
                        guard current.goal?.status == (intent.action == .resume ? .paused:.active) else{continue}
                        if let requested=codexSubagentGoals.requestedChange {
                            result=try await requested(target,session.cwd,current,intent.action,UUID(),paths.directory,authorize)
                        } else {result=try await codexSubagentGoals.change(target,session.cwd,current,intent.action,authorize)}
                    }
                    try await authorize()
                    guard CodexGoalIntentRecovery.sameGoal(intent.expected,result),result.goal?.status==CodexGoalIntentRecovery.desired(intent.action),
                          intent.action != .wait || result.executionState=="idle" else{throw AppError.message("요청한 Goal 상태를 아직 확인하지 못했습니다.")}
                    receipt.phase = .confirmed;receipt.result=result;receipt.detail="저장된 요청과 현재 Goal 상태를 대조해 복구했습니다."
                    try ledger.finish(receipt)
                } catch is CancellationError {return}
                catch {receipt.phase = .unknown;receipt.detail="Goal 상태 복구 대기: "+error.localizedDescription;try? ledger.finish(receipt)}
                break
            }
        }
    }

    private final class SubagentGoalDispatch {var started=false}
    public func changeCodexSubagentGoal(sessionID:String,expected:CodexSubagentGoal,action:CodexSubagentGoalAction,requestID:UUID) async throws ->CodexSubagentGoalReceipt {
        guard let session=sessions[sessionID],let goal=expected.goal,
              UUID(uuidString:expected.threadID) != nil,UUID(uuidString:goal.instanceID ?? "") != nil,
              expected.threadID != expected.rootThreadID else {throw AppError.message("현재 서브에이전트 Goal을 다시 확인해주세요.")}
        let target=try await subagentGoalTarget(session,root:expected.rootThreadID)
        let binding=PromptDetector.fingerprint([sessionID,target.home,expected.rootThreadID,expected.threadID,expected.parentThreadID,goal.revision,expected.turnID ?? "",action.rawValue].joined(separator:"\u{0}"))
        let ledger=try CodexSubagentGoalActionStore(path:paths.directory.appendingPathComponent("subagent-goal-actions.sqlite").path)
        if let existing=try ledger.read(requestID) {
            guard existing.binding==binding else {throw AppError.message("다른 Goal 요청에 사용한 식별자입니다.")}
            return existing
        }
        let key=target.home+"\u{0}"+expected.threadID
        let validGoalAction = action == .pause ? goal.status == .active:
            action == .resume ? goal.status == .paused:
                goal.status == .paused && expected.executionState != "idle" && expected.turnID != nil
        guard !changingGoalThreads.contains(key),!changingGoals.contains(sessionID),!automaticInputBusy(sessionID),
              !remoteInputSessions.contains(sessionID),!codexAccountInputHeld(sessionID),!codexAccountContinuationHeld(sessionID),
              validGoalAction else {throw AppError.message("진행 중인 입력·계정 전환 또는 Goal 상태를 먼저 확인해주세요.")}
        changingGoalThreads.insert(key);changingGoals.insert(sessionID)
        defer {changingGoalThreads.remove(key);changingGoals.remove(sessionID)}
        var receipt=CodexSubagentGoalReceipt(requestID:requestID,binding:binding,phase:.reserved,result:nil,detail:"요청 결과를 확인 중입니다. 같은 요청은 다시 보내지 않습니다.",
            intent:.init(sessionID:sessionID,home:target.home,expected:expected,action:action))
        try ledger.reserve(receipt)
        let dispatch=SubagentGoalDispatch()
        do {
            let authorize:@Sendable () async throws ->Void = {[self] in
                let fresh=try await self.subagentGoalTarget(session,root:expected.rootThreadID)
                try await MainActor.run {
                    guard fresh.home==target.home,!self.codexAccountInputHeld(sessionID),!self.codexAccountContinuationHeld(sessionID),
                          !self.automaticInputBusy(sessionID),self.changingGoalThreads.contains(key) else {throw AppError.message("Goal 변경 직전에 연결이나 입력 상태가 바뀌었습니다.")}
                    dispatch.started=true
                }
            }
            let result:CodexSubagentGoal
            if let requested=codexSubagentGoals.requestedChange {
                result=try await requested(target,session.cwd,expected,action,requestID,paths.directory,authorize)
            }else {result=try await codexSubagentGoals.change(target,session.cwd,expected,action,authorize)}
            let fresh=try await subagentGoalTarget(session,root:expected.rootThreadID)
            let expectedStatus:CodexGoal.Status = action == .resume ? .active:.paused
            guard dispatch.started,fresh.home==target.home,result.rootThreadID==expected.rootThreadID,result.threadID==expected.threadID,
                  result.goal?.instanceID==goal.instanceID,result.goal?.status==expectedStatus else {throw AppError.message("Goal 변경 결과가 예상 상태와 다릅니다.")}
            receipt.phase = .confirmed;receipt.result=result
            switch action {
            case .resume: receipt.detail="Goal을 재개했습니다."
            case .pause: receipt.detail=result.executionState=="idle" ? "Goal을 일시정지하고 현재 작업이 끝난 것을 확인했습니다.":"Goal은 일시정지했습니다. 현재 작업은 계속 실행 중입니다. ‘작업 종료 대기’로 기다릴 수 있습니다."
            case .wait: receipt.detail=result.executionState=="idle" ? "일시정지된 Goal의 현재 작업이 끝난 것을 확인했습니다.":"Goal은 일시정지 상태입니다. 작업 종료를 아직 확인하지 못했습니다. 다시 기다릴 수 있습니다."
            }
        } catch {
            receipt.phase=dispatch.started ? .unknown:.notStarted
            receipt.detail=dispatch.started ? "요청 결과를 확인하지 못했습니다. 자동으로 다시 보내지 않습니다. 현재 상태를 새로 확인해주세요.":error.localizedDescription
        }
        try ledger.finish(receipt)
        let summary:String
        switch action {case .pause:summary="서브에이전트 Goal 일시정지";case .resume:summary="서브에이전트 Goal 재개";case .wait:summary="서브에이전트 작업 종료 대기"}
        _ = log(AuditEvent(sessionID:sessionID,summary:summary,outcome:receipt.detail,source:"서브에이전트 관리",context:AuditContext(session:session)))
        return receipt
    }

    public func codexApprovalSubagents(sessionID: String) async throws -> [CodexSubagentRow] {
        guard let session = sessions[sessionID], let binding = session.codexApprovalBinding,
              session.agent == .codex, session.phase != .ended else { throw AppError.message("연결된 Codex 부모 대화를 선택해주세요.") }
        guard let source = codexHistorySession(session) else { throw AppError.message("현재 대화와 연결된 부모 대화가 다릅니다.") }
        let target = try await questionTransport.prepareQueue(session, binding.threadID)
        try validateCodexQueueSession(session, threadID: binding.threadID)
        let activity = try await Task.detached(priority: .utility) { try CodexSubagentApprovals.readActivity(target: target, cwd: source.cwd) }.value
        try validateCodexQueueSession(session, threadID: binding.threadID)
        guard let live = sessions[sessionID], live.codexApprovalBinding?.threadID == binding.threadID,
              codexHistorySession(live)?.cwd == source.cwd else { throw CancellationError() }
        sessions[sessionID]?.codexActivity = activity
        publish()
        return activity.children.map { CodexSubagentRow(id: $0.id, title: $0.title, status: $0.phase.title) }
    }

    private func observeNewCodexChild(_ session: AgentSession) {
        // The parent TUI can report a spawn without ever drawing the child's
        // permission. The text wakes discovery; only the bound root owns replies.
        let id = session.id
        guard !remoteInputStopped, store.value("codexApprovalBinding:" + id) == nil else { return }
        childParentLookup[id] = .distantFuture
        Task { [weak self] in
            guard let self else { return }
            defer { self.childParentLookup[id] = Date().addingTimeInterval(15) }
            do {
                let thread: String
                if let known = self.questionThreadBySession[id], UUID(uuidString: known) != nil { thread = known }
                else { thread = try await self.questionTransport.prepareMessage(session).threadID }
                try await self.connectCodexApprovals(sessionID: id, threadID: thread, discovered: true)
            } catch { /* The next observation can retry once the parent is identifiable. */ }
        }
    }

    public func connectCodexApprovals(sessionID: String, threadID: String?) async throws {
        try await connectCodexApprovals(sessionID: sessionID, threadID: threadID, discovered: false)
    }

    func connectCodexApprovals(sessionID: String, threadID: String?, discovered: Bool, observing: Bool = false) async throws {
        guard let session = sessions[sessionID], session.agent == .codex, session.phase != .ended,
              !automaticInputBusy(sessionID) else { throw AppError.message("세션의 입력 처리가 끝난 뒤 다시 연결해주세요.") }
        var binding: CodexApprovalBinding?
        if let threadID {
            guard !sessions.values.contains(where: { $0.id != sessionID && $0.phase != .ended && $0.codexApprovalBinding?.threadID == threadID }) else {
                throw AppError.message("이 부모 대화는 다른 세션에 연결돼 있습니다.")
            }
            let target = try await questionTransport.prepareQueue(session, threadID)
            try await codexQueue.validate(target, session.cwd)
            let choices = try await Task.detached { try CodexSubagentApprovals.roots(target: target, cwd: session.cwd) }.value
            guard let choice = choices.first(where: { $0.id == threadID }) else { throw AppError.message("실행 중인 부모 대화를 다시 선택해주세요.") }
            binding = CodexApprovalBinding(threadID: threadID, title: choice.title, discovered: discovered)
        }
        guard sessions[sessionID]?.pid == session.pid, sessions[sessionID]?.started == session.started,
              sessions[sessionID]?.cwd == session.cwd, sessions[sessionID]?.phase != .ended,
              threadID == nil || !sessions.values.contains(where: { $0.id != sessionID && $0.phase != .ended && $0.codexApprovalBinding?.threadID == threadID }),
              !automaticInputBusy(sessionID) else { throw AppError.message("원본 세션이 바뀌었습니다.") }
        if discovered {
            guard !remoteInputStopped, observing || (!snapshot.paused && sessions[sessionID]?.automatic == true),
                  sessions[sessionID]?.codexApprovalBinding == nil, store.value("codexApprovalBinding:" + sessionID) == nil,
                  questionThreadBySession[sessionID].map({ $0 == threadID }) ?? true,
                  groupConversationStarts[sessionID].map({ $0.id == threadID || ($0.id == nil && $0.since == .distantPast) }) ?? true else { return }
        }
        try store.set("codexApprovalBinding:" + sessionID, binding.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } ?? "")
        codexApprovalTasks.removeValue(forKey: sessionID)?.cancel()
        codexApprovalEpochs.removeValue(forKey: sessionID)
        codexStatusHomes.removeValue(forKey: sessionID)
        codexApprovalSignals.removeValue(forKey: sessionID)
        approvalScreenRequestedAt.removeValue(forKey: sessionID)
        clearFencedCodexVerification(sessionID)
        screens.removeValue(forKey: sessionID)
        sessions[sessionID]?.codexApprovalBinding = binding
        sessions[sessionID]?.codexActivity = nil
        reconcileCodexApprovalTasks(); reconcileCodexStatusObserver(); publish()
    }

    private func retireApprovalWork(_ id: String) {
        codexApprovalTasks.removeValue(forKey: id)?.cancel()
        codexApprovalEpochs.removeValue(forKey: id)
        codexApprovalSignals.removeValue(forKey: id)
        codexStatusHomes.removeValue(forKey: id)
        codexStatusObserver.reads.clear(id)
        approvalScreenRequestedAt.removeValue(forKey: id)
        sessions[id]?.codexActivity = nil
        clearFencedCodexVerification(id)
        screens.removeValue(forKey: id)
    }

    // A confirmed transition invalidates all in-flight grants. Manual connections
    // keep their selected root and can only resume when it is the current root.
    func transitionCodexConversation(_ runtime: String, to next: UUID?, at: Date) {
        guard let session = sessions[runtime], session.agent == .codex else { return }
        let thread = next?.uuidString.lowercased()
        groupConversationStarts[runtime] = (thread, at)
        groupReadScreens.removeValue(forKey: runtime)
        groupConnectionObservation = nil
        retireApprovalWork(runtime)
        sessions[runtime]?.codexQuestionsError = nil
        sessions[runtime]?.completionError = nil
        if let prior = questionThreadBySession[runtime], prior.lowercased() != thread {
            questionThreadBySession.removeValue(forKey: runtime)
            sessions[runtime]?.queuedQuestions = nil
            sessions[runtime]?.codexQuestionsObservedAt = nil
        }
        if let next, let old = session.codexApprovalBinding, UUID(uuidString: old.threadID) != next {
            if old.discovered == true, store.value("codexApprovalBinding:" + runtime) != "" {
                let replacement = CodexApprovalBinding(threadID: next.uuidString.lowercased(),
                    title: session.displayedTerminalTitle, discovered: true)
                do {
                    try store.set("codexApprovalBinding:" + runtime, String(decoding: try JSONEncoder().encode(replacement), as: UTF8.self))
                    sessions[runtime]?.codexApprovalBinding = replacement
                } catch {
                    sessions[runtime]?.codexApprovalBinding?.status = "새 대화의 자동 연결을 저장하지 못했습니다."
                }
            } else {
                sessions[runtime]?.codexApprovalBinding?.status = "고정한 부모 대화와 현재 대화가 달라 승인을 보류했습니다."
            }
        }
        reconcileCodexApprovalTasks()
        reconcileCodexStatusObserver()
    }

    private func currentApprovalRoot(_ session: AgentSession) -> Bool {
        guard session.phase != .ended, let root = session.codexApprovalBinding?.threadID,
              let uuid = UUID(uuidString: root), !isRetiredCodexConversation(session.id, id: uuid),
              fencedCodexThreadBinding(for: session) == .bound(root.lowercased()) else { return false }
        if let saved = codexDirectories[session.id], !saved.retired, saved.id != uuid { return false }
        return true
    }

    private func hasCodexApprovalConflict(_ session: AgentSession) -> Bool {
        fencedCodexThreadBinding(for: session) == .conflicted ||
            (session.codexApprovalBinding != nil && !currentApprovalRoot(session))
    }

    func statusTarget(_ session: AgentSession) -> CodexStatusObserver.Target? {
        let id = session.id
        guard !remoteInputStopped, !snapshot.paused, session.agent == .codex, session.terminal == .terminal,
              session.phase != .ended, session.automatic, !codexAccountInputHeld(id) else { return nil }
        let saved = codexDirectories[id].flatMap { record in
            !record.retired && record.tty == session.tty && record.terminal == session.terminal ? record : nil
        }
        let thread: UUID?
        if hasCodexApprovalConflict(session) {
            // A pinned connection cannot grant anything in the replacement.
            // Keep listening passively to the verified new root.
            guard let saved else { return nil }
            if let status = groupStatusIdentities[id], status.home == saved.home,
               UUID(uuidString: status.conversationID) == saved.id,
               groupConversationStarts[id]?.id.flatMap(UUID.init(uuidString:)) == saved.id,
               status.matches(session, home: saved.home) {
                thread = saved.id
            } else {
                // A verified tab may resume passive observation across app
                // restarts without transferring the old approval selection.
                guard groupConversationStarts[id]?.id.map({ UUID(uuidString: $0) == saved.id }) ?? true,
                      let last = codexConnectionIndicators[id], last.binding == session.codexApprovalBinding?.threadID.lowercased(),
                      last.tab?.terminalSessionID == saved.tab,
                      last.id == saved.id, last.home == saved.home, last.pid == session.pid, last.started == session.started,
                      last.tty == session.tty, last.terminal == session.terminal, last.cwd == session.cwd else { return nil }
                thread = last.id
            }
        } else if case .bound(let value) = fencedCodexThreadBinding(for: session) {
            thread = UUID(uuidString: value)
        } else { thread = saved?.id }
        guard let thread, !isRetiredCodexConversation(id, id: thread),
              let home = codexStatusHomes[id] ?? saved?.home, home.hasPrefix("/"),
              saved.map({ $0.id == thread && $0.home == home }) ?? true else { return nil }
        return .init(sessionID: id, pid: session.pid, tty: session.tty, thread: thread, home: home)
    }

    func reconcileCodexStatusObserver() {
        guard usesLiveDiagnosticTargets, pollTask != nil, screenConnections[.terminal]?.enabled == true else {
            codexStatusObserver.update([], engine: self)
            codexApprovalDaemon.update([], engine: self)
            return
        }
        let targets = Set(sessions.values.compactMap(statusTarget))
        codexStatusObserver.update(targets, engine: self)
        codexApprovalDaemon.update(targets.compactMap(daemonTarget), engine: self)
    }

    func daemonTarget(_ target: CodexStatusObserver.Target) -> CodexDaemonTarget? {
        let id = target.sessionID
        guard let session = sessions[id], screenConnections[.terminal]?.enabled == true,
              store.value("codexApprovalBinding:" + id) != "",
              !hasCodexApprovalConflict(session) else { return nil }
        let thread = target.thread.uuidString.lowercased()
        let bound = fencedCodexThreadBinding(for: session) == .bound(thread)
        let cwd = codexDirectories[id].flatMap { $0.retired ? nil : $0.cwd } ?? session.cwd
        guard TerminalProfileEntry.path(cwd) else { return nil }
        let title = CodexProfileConversationBinding.terminalName(session.terminalTitle, cwd: cwd)
            .map { $0 + " | " + URL(fileURLWithPath: cwd).lastPathComponent }
        guard bound || title != nil else { return nil }
        return .init(session: id, pid: target.pid, tty: target.tty, home: target.home, thread: thread,
                     cwd: cwd, title: bound ? nil : title, bound: bound)
    }

    private func daemonScreenPrompt(_ prompt: ApprovalPrompt) -> Bool {
        if case .command = CodexScreenCommand.read(prompt.dialog) { return true }
        return CodexMCPConsent.isScreenPrompt(prompt)
    }

    @discardableResult func cancelCodexScreenReservation(_ id: String) -> Bool {
        guard let state = screens[id], !state.attempted, daemonScreenPrompt(state.prompt) else { return false }
        screens[id]?.scheduledID = nil
        return true
    }

    func codexStatusChanged(_ id: String, event: CodexStatusEvent) {
        guard let session = sessions[id], statusTarget(session) != nil,
              screenConnections[.terminal]?.enabled == true else { return }
        if event.state == .waiting {
            approvalScreenRequestedAt[id] = event.received
            codexApprovalDaemon.wake(id, thread: event.thread)
        } else {
            approvalScreenRequestedAt.removeValue(forKey: id)
        }
        requestApprovalScreen(session)
        codexApprovalSignals[id]?.notify()
    }

    private func reconcileCodexApprovalTasks() {
        for id in Array(codexApprovalTasks.keys) where sessions[id].map(currentApprovalRoot) != true {
            codexApprovalTasks.removeValue(forKey: id)?.cancel()
            codexApprovalEpochs.removeValue(forKey: id)
            codexStatusHomes.removeValue(forKey: id)
            codexApprovalSignals.removeValue(forKey: id)
            approvalScreenRequestedAt.removeValue(forKey: id)
        }
        for session in sessions.values where currentApprovalRoot(session) && codexApprovalTasks[session.id] == nil {
            let id = session.id, binding = session.codexApprovalBinding!, transport = questionTransport
            let epoch = UUID(); codexApprovalEpochs[id] = epoch
            let signal = RemoteTerminalChangeSignal()
            codexApprovalSignals[id] = signal
            let changes = signal.observe(initiallyPending: false)
            codexApprovalTasks[id] = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, !self.remoteInputStopped else { break }
                    do {
                        guard let current = self.sessions[id], current.phase != .ended,
                              current.codexApprovalBinding?.threadID == binding.threadID else { break }
                        guard let source = self.codexHistorySession(current) else {
                            await changes.waitForChange(timeout: 3)
                            continue
                        }
                        do {
                            let holdReason=self.codexApprovalHoldReason(sessionID:id)
                            let approvalsEnabled = current.automatic && !self.snapshot.paused && holdReason == nil
                            let target = try await transport.prepareQueue(current, binding.threadID)
                            guard !Task.isCancelled, self.codexApprovalEpochs[id] == epoch else { break }
                            if let saved = self.codexDirectories[id], !saved.retired, saved.home != target.home {
                                throw AppError.message("현재 대화의 서버가 변경되었습니다.")
                            }
                            if self.codexStatusHomes[id] != target.home {
                                self.codexStatusHomes[id] = target.home
                                self.reconcileCodexStatusObserver()
                            }
                            let reader = self.processReader
                            let engine = self
                            let count = try await Task.detached(priority: .userInitiated) {
                                try await CodexSubagentApprovals.poll(target: target, cwd: source.cwd, approvalsEnabled: approvalsEnabled,
                                    guardPaths: { await engine.sessionGuardPaths(source.cwd) },
                                    observed: { activity in await engine.setCodexActivity(id, epoch: epoch, activity: activity) },
                                    guarded: { risk, key in
                                    await engine.recordCodexServerGuard(current, threadID: binding.threadID, epoch: epoch, risk: risk, key: key)
                                }, authorize: { approval in
                                    guard let records = try? reader(), records.contains(where: { $0.key == current.id && $0.agent == .codex && "/dev/" + $0.tty == current.tty }) else { return false }
                                    return await engine.reserveCodexApproval(current, target: target, cwd: source.cwd, epoch: epoch, approval: approval)
                                }, completed: { approval, confirmed in
                                    await engine.finishCodexApproval(current, approval: approval, confirmed: confirmed)
                                })
                            }.value
                            guard self.codexApprovalEpochs[id] == epoch else { break }
                            self.setCodexApprovalStatus(id, threadID: binding.threadID, message: self.codexApprovalHoldReason(sessionID:id) ?? (!approvalsEnabled ? (self.snapshot.paused ? "전체 일시정지 중 · 상태 확인 중" : holdReason != nil ? "보류 해제 · 승인 연결 확인 중" : "자동 승인 꺼짐 · 상태 확인 중") : count.review > 0 ? "직접 확인할 요청 \(count.review)건 · 해당 서브에이전트에서 확인해주세요" : count.responded > 0 ? "승인 응답 \(count.responded)건 처리 · 자식 요청 감시 중" : "부모·서브에이전트 승인 요청 감시 중"))
                        }
                    } catch {
                        guard self.codexApprovalEpochs[id] == epoch else { break }
                        self.sessions[id]?.codexActivity = nil
                        self.publish()
                        self.setCodexApprovalStatus(id, threadID: binding.threadID, message: "연결 확인 필요: " + error.localizedDescription)
                    }
                    let watching = self.sessions[id].flatMap(self.statusTarget).map(self.codexStatusObserver.verifies) == true
                    let quiet = self.sessions[id]?.codexActivity.map { $0.children.isEmpty } == true
                    await changes.waitForChange(timeout: watching && quiet ? 12 : 3)
                }
            }
        }
    }
    private func setCodexActivity(_ id: String, epoch: UUID, activity: CodexActivitySnapshot) {
        guard codexApprovalEpochs[id] == epoch, sessions[id]?.phase != .ended,
              sessions[id]?.codexApprovalBinding?.threadID == activity.parent.id else { return }
        if let session = sessions[id], activity.hasNewApproval(since: session.codexActivity) {
            requestApprovalScreen(session)
        }
        sessions[id]?.codexActivity = activity
        publish()
    }
    private func setCodexApprovalStatus(_ id: String, threadID: String, message: String) {
        guard sessions[id]?.codexApprovalBinding?.threadID == threadID,
              sessions[id]?.codexApprovalBinding?.status != message else { return }
        sessions[id]?.codexApprovalBinding?.status = message; publish()
    }
    private func recordCodexServerGuard(_ original: AgentSession, threadID: String, epoch: UUID,
                                       risk: SystemCommandRisk, key: String) {
        guard codexApprovalEpochs[original.id] == epoch, let session = sessions[original.id], session.phase != .ended,
              session.codexApprovalBinding?.threadID == threadID else { return }
        recordToolGuard(risk, identity: "codex-server:" + key, session: session, source: "Codex 부모·서브에이전트")
    }
    private func reserveCodexApproval(_ original: AgentSession, target: CodexReplyTarget, cwd: String, epoch: UUID, approval: CodexServerApproval) async -> Bool {
        let held = await userInputHasPriority(original.id, backgroundOnly: original.terminal == .terminal)
        guard !Task.isCancelled, !remoteInputStopped, !snapshot.paused, let current = sessions[original.id], current.automatic,
              !held, !automaticInputBusy(original.id),
              codexApprovalHoldReason(sessionID: original.id) == nil,
              current.phase != .ended, current.pid == original.pid, current.started == original.started,
              current.tty == original.tty, current.cwd == original.cwd,
              codexHistorySession(current)?.cwd == cwd, current.codexApprovalBinding?.threadID == target.threadID,
              codexDirectories[current.id].map({ !$0.retired && $0.home == target.home }) ?? true,
              codexApprovalEpochs[original.id] == epoch,
              store.value("codexApprovalAttempt:" + approval.key) == nil,
              approval.unchangedDeletionRisk(in: sessionGuardPaths(cwd)) else { return false }
        return persistCodexReservation(original, approval: approval, key: approval.key)
    }

    func authorizeCodexDaemon(_ target: CodexDaemonTarget, request: JSONObject, token: String) async -> (AgentSession, CodexServerApproval)? {
        let id = target.session
        guard codexApprovalDaemon.current(target, token: token),
              CodexDaemonRequest.eligible(request, thread: target.thread),
              let original = sessions[id], let params = request["params"] as? JSONObject else { return nil }
        let paths = sessionGuardPaths(target.cwd)
        let approval = await Task.detached(priority: .userInitiated) { () -> CodexServerApproval? in
            guard let parsed = CodexServerApproval.parse(request, threads: [target.thread: ["cwd": target.cwd]], guardPaths: paths) else { return nil }
            if let check = parsed.commandCheck, parsed.risk == nil {
                let safe = GuardPaths.$current.withValue(paths) {
                    let commands = [check.text, CodexSubagentApprovals.unwrapShellCommand(check.text)].compactMap { $0 }
                    return commands.allSatisfy {
                        SystemCommandRisk.detect($0, cwd: check.cwd, inspectOperands: true, verifiedCommand: $0) == nil
                    }
                }
                guard safe else { return nil }
            }
            return parsed
        }.value
        guard let approval else { return nil }
        let held = await userInputHasPriority(id, backgroundOnly: true, serverCallback: true)
        // The callback ID is scoped to its connection. Retain the durable
        // turn/item identity across a broken acknowledgement or a relaunch.
        let item = params["itemId"] as? String ?? ""
        let rpc = item.isEmpty ? (CodexQueueConnection.requestKey(approval.id) ?? "") : ""
        let identity = [target.thread, params["turnId"] as? String ?? "", item, rpc,
                        params["approvalId"] as? String ?? "", request["method"] as? String ?? ""]
        guard let bytes = try? JSONEncoder().encode(identity) else { return nil }
        let key = "root-" + PromptDetector.fingerprint(String(decoding: bytes, as: UTF8.self))
        guard !held, !Task.isCancelled, !remoteInputStopped, !snapshot.paused, !automaticInputBusy(id),
              !hasOSPermissionWait(id), groupHookRisk[id] == nil, systemSafetyStates[id]?.notice.isPending != true,
              let current = sessions[id], current.started == original.started, current.cwd == original.cwd,
              !current.pendingInTerminal, screens[id]?.attempted != true,
              let live = statusTarget(current), daemonTarget(live) == target,
              codexApprovalDaemon.current(target, token: token),
              store.value("codexApprovalAttempt:" + key) == nil,
              approval.unchangedDeletionRisk(in: sessionGuardPaths(target.cwd)),
              persistCodexReservation(current, approval: approval, key: key) else { return nil }
        cancelCodexScreenReservation(id)
        return (current, approval)
    }

    private func persistCodexReservation(_ original: AgentSession, approval: CodexServerApproval, key: String) -> Bool {
        let event = AuditEvent(sessionID: original.id, summary: approval.summary, outcome: "서버 승인 응답 시도 · 결과 미확인",
            source: "Codex 부모·서브에이전트", context: AuditContext(session: original), request: approval.request,
            answer: approval.risk == nil ? "accept (이번 요청)" : "decline · " + approval.risk!.title)
        guard log(event) else { return false }
        do {
            try store.set("codexApprovalAttempt:" + key, "attempted")
            codexServerInputReservations[original.id] = approval.key
            automaticInputSessions.insert(original.id)
            return true
        } catch { return false }
    }
    func finishCodexApproval(_ session: AgentSession, approval: CodexServerApproval, confirmed: Bool) {
        defer {
            if codexServerInputReservations[session.id] == approval.key {
                codexServerInputReservations.removeValue(forKey: session.id)
                automaticInputSessions.remove(session.id)
                scheduleScreenApproval(session.id)
            }
        }
        _ = log(AuditEvent(sessionID: session.id, summary: approval.summary,
            outcome: confirmed ? (approval.risk == nil ? "서버 승인 확인" : "시스템 변경 거절 확인") : "서버 응답 결과 미확인 · 중복 전송하지 않음",
            source: "Codex 부모·서브에이전트", context: AuditContext(session: session), request: approval.request))
        publish()
    }

    private static func isCodexFileEdit(_ prompt:ApprovalPrompt,agent:AgentKind)->Bool {
        agent == .codex && prompt.dialog.prefix(256).filter { !$0.isWhitespace }.hasPrefix("Wouldyouliketomakethefollowingedits?")
    }
    func sessionGuardPaths(_ cwd: String) -> GuardPaths {
        // Capturing the dictionary snapshots its copy-on-write storage. Only a path-bearing
        // deletion needs to enumerate sessions or resolve their directory aliases.
        let active = sessions
        return GuardPaths.current.withSessionDirectories(requesting: cwd,
            live: active.values.reduce(into: Set<String>()) { result, session in
                guard session.phase != .ended else { return }
                if session.cwd.hasPrefix("/") { result.insert(session.cwd) }
                if let childDirectories = session.codexActivity?.liveDirectories { result.formUnion(childDirectories) }
            })
    }

    func sessionCommandRisk(tool: String, input: JSONObject, summary: String, cwd: String) -> SystemCommandRisk? {
        GuardPaths.$current.withValue(sessionGuardPaths(cwd)) {
            SystemCommandRisk.detect(tool: tool, input: input, summary: summary, cwd: cwd)
        }
    }

    private func questionAllowsAutomaticReply(_ choice: TerminalChoiceQuestion, cwd: String) -> Bool {
        let risk = GuardPaths.$current.withValue(sessionGuardPaths(cwd)) {
            SystemCommandRisk.detect(([choice.question] + choice.options).joined(separator: "\n"), cwd: cwd)
        }
        return risk?.blocksAutomatically != true && risk?.kind != .fileDeletion
    }

    func screenApprovalRisk(_ prompt: ApprovalPrompt, agent: AgentKind, cwd: String) -> SystemCommandRisk? {
        GuardPaths.$current.withValue(sessionGuardPaths(cwd)) {
            Self.classifyScreenApproval(prompt, agent: agent, cwd: cwd)
        }
    }

    static let footerPercentages = [
        ("contextUsedPercent", try! NSRegularExpression(pattern: #"(?i)\b(?:ctx|context used)\s*[:=]?\s*(\d{1,3})%"#)),
        ("contextRemainingPercent", try! NSRegularExpression(pattern: #"(?i)\b(\d{1,3})%\s+context left"#)),
        ("fiveHourUsedPercent", try! NSRegularExpression(pattern: #"(?i)\b5h\s*[:=]?\s*(\d{1,3})%"#)),
    ]
    private static let selectedOption = try! NSRegularExpression(pattern: #"^[›❯»>]\s*1\.\s+"#)
    private static let deletionDescription = try! NSRegularExpression(pattern: #"(?i)^description:\s*(?:delete|remove)(?:\s|$)"#)
    private static let diffCounts = try! NSRegularExpression(pattern: #"^\d+\s+[+-]| \(\+\d+ -\d+\)$"#)
    private static let trailingCounts = try! NSRegularExpression(pattern: #" \(\+[0-9]+ -[0-9]+\)$"#)
    private static let numberedPath = try! NSRegularExpression(pattern: #"^\d+\s"#)
    private static let selectedOptionLine = try! NSRegularExpression(pattern: #"(?m)^\s*[›❯»>]\s*1\.\s+"#)

    private static func classifyScreenApproval(_ prompt:ApprovalPrompt,agent:AgentKind,cwd:String)->SystemCommandRisk? {
        if agent == .agy {
            guard !cwd.isEmpty, prompt.verifiedServerCommandCWD == cwd,
                  let command = prompt.verifiedServerCommand, !command.isEmpty else {
                return SystemCommandRisk(.screenIncomplete, target: "agy 실행 승인창", unresolved: true)
            }
            let verified = SystemCommandRisk.detect(tool: "run_command", input: ["command": command], cwd: cwd)
            let screen = prompt.summary == command ? nil : SystemCommandRisk.detect(tool: "run_command", input: ["command": prompt.summary], cwd: cwd)
            let risks = [verified, screen].compactMap { $0 }
            return risks.first(where: \.blocksAutomatically) ?? risks.first
        }
        if agent == .claude, let path = prompt.fileEditDestination {
            return SystemCommandRisk.fileWriteRisk(path, cwd: cwd)
        }
        if isCodexFileEdit(prompt, agent: agent) {
            let rows = prompt.dialog.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            let body = rows.prefix { selectedOption.screenRange(in: $0) == nil }
            var risks = [FileDeletionCommand.patchRisk(body.joined(separator: "\n"), cwd: cwd)].compactMap { $0 }
            let deletion = body.indices.contains { i in
                guard body[i].hasPrefix("Description:") else { return false }
                let description = body[i...].prefix { !$0.isEmpty && !$0.hasPrefix("Destination:") }.joined()
                return deletionDescription.screenRange(in: description) != nil
            }
            let deletionHeaders = ["Deleted ", "Delete File: ", "*** Delete File: "]
            let headers = deletionHeaders + ["Destination: ", "*** Add File: ", "*** Update File: ", "*** Move to: "]
            var writes = Set<String>(), removals = Set<String>()
            var paragraphStart = body.startIndex
            for i in body.indices {
                let row = body[i]
                if row.isEmpty { paragraphStart = i + 1; continue }
                if let header = headers.first(where: row.hasPrefix) {
                    paragraphStart = i + 1
                    var path = String(row.dropFirst(header.count))
                    // Terminal wraps a destination across rows. Reassemble up to the next field or diff.
                    for rest in body.dropFirst(i + 1) {
                        guard !rest.isEmpty, !headers.contains(where: rest.hasPrefix), !rest.hasPrefix("Description:"),
                              !rest.hasPrefix("*** "), !rest.hasPrefix("@@"), !rest.hasPrefix("+"), !rest.hasPrefix("-"),
                              diffCounts.screenRange(in: rest) == nil else { break }
                        path += rest
                    }
                    if deletion || deletionHeaders.contains(header) { removals.insert(path) }
                    else { writes.insert(path) }
                } else if let counts = trailingCounts.screenRange(in: row) {
                    // A diff summary starts a new paragraph. The path can wrap before the counts.
                    let last = String(row[..<counts.lowerBound])
                    let path = body[paragraphStart..<i].joined() + last
                    paragraphStart = i + 1
                    if last.hasPrefix("/") && last != path {
                        if deletion { removals.insert(last) } else { writes.insert(last) }
                    }
                    guard !path.isEmpty, !path.hasPrefix("+"), !path.hasPrefix("-"), !path.hasPrefix("@@"),
                          numberedPath.screenRange(in: path) == nil else { continue }
                    if deletion { removals.insert(path) } else { writes.insert(path) }
                }
            }
            // Some terminal layouts quote paths with spaces. Check both readings.
            func displayedPaths(_ paths: Set<String>) -> Set<String> {
                let unquoted = paths.compactMap { path -> String? in
                    guard path.count >= 2, let first = path.first, first == "'" || first == "\"", path.last == first else { return nil }
                    return String(path.dropFirst().dropLast())
                }
                return paths.union(unquoted)
            }
            if deletion && removals.isEmpty { risks.append(FileDeletionCommand.review) }
            for path in displayedPaths(removals) {
                if let risk = FileDeletionCommand.pathRisk(path, cwd: cwd, literalPath: true) { risks.append(risk) }
            }
            for path in displayedPaths(writes) {
                if path.contains("…") { risks.append(FileDeletionCommand.review) }
                else if let risk = SystemCommandRisk.fileWriteRisk(path, cwd: cwd) { risks.append(risk) }
            }
            if !writes.isEmpty || !removals.isEmpty || !risks.isEmpty {
                return risks.first(where: \.blocksAutomatically) ?? risks.first
            }
            return SystemCommandRisk.detect("write_text " + prompt.summary, cwd: cwd)
        }
        if agent == .codex {
            let body = CodexScreenCommand.read(prompt.dialog)
            if prompt.serverVerifiedFence {
                if case .command = body {
                    guard let serverCmd = prompt.verifiedServerCommand, !serverCmd.isEmpty else {
                        return SystemCommandRisk(.screenIncomplete, target: "Codex 실행 승인창", unresolved: true)
                    }
                    let serverCWD = prompt.verifiedServerCommandCWD ?? cwd
                    let rawRisk = SystemCommandRisk.detect(serverCmd, cwd: serverCWD, inspectOperands: true, verifiedCommand: serverCmd)
                    let unwrappedRisk = CodexSubagentApprovals.unwrapShellCommand(serverCmd).flatMap {
                        SystemCommandRisk.detect($0, cwd: serverCWD, inspectOperands: true, verifiedCommand: $0)
                    }
                    let screenRisk = body.risk(cwd: cwd)
                    let risks = [rawRisk, unwrappedRisk, screenRisk].compactMap { $0 }
                    return risks.first(where: \.blocksAutomatically) ?? risks.first
                }
            }
            switch body {
            case .incomplete, .command: return body.risk(cwd: cwd)
            case .other:
                if let option = selectedOptionLine.screenRange(in: prompt.dialog) {
                    return SystemCommandRisk.detect(String(prompt.dialog[..<option.lowerBound]), cwd: cwd)
                }
            }
        }
        return SystemCommandRisk.detect(prompt.summary, cwd: cwd)
    }
    private func setChildApprovalReceipt(_ receipt: CodexChildApprovalNavigation.Receipt?, for id: String) throws {
        guard childApprovalReceipts[id] != receipt else { return }
        var next = childApprovalReceipts
        next[id] = receipt
        try store.set("childApprovalReceipts", String(decoding: try JSONEncoder().encode(next), as: UTF8.self))
        childApprovalReceipts = next
    }
    private func clearChildApprovalReceipt(_ id: String) {
        do { try setChildApprovalReceipt(nil, for: id) }
        catch { snapshot.health.auditError = error.localizedDescription }
    }

    private func rescheduleHeldScreenApproval(_ id: String, scheduledID: UUID, delay suppliedDelay: TimeInterval? = nil) {
        guard screens[id]?.scheduledID == scheduledID else { return }
        screens[id]?.scheduledID = nil
        guard !Task.isCancelled, let session = sessions[id],
              (session.channel.isScreen || (session.agent == .agy && agyScreenChannel(for: session).isScreen)),
              session.phase != .ended else { return }
        // A pending dialog can stay completely still after both apps are hidden.
        // Re-enter the normal validation path even if no new frame arrives.
        let effectiveChannel = session.agent == .agy ? agyScreenChannel(for: session) : session.channel
        let hostDelay = ScreenHost(channel: effectiveChannel).map { AutomationIPC.shared.readRetryDelay($0.title) } ?? 1
        let delay = max(suppliedDelay ?? 1, hostDelay)
        screens[id]?.retryAfter = Date().addingTimeInterval(delay)
        scheduleScreenApproval(id)
    }

    func scheduleScreenApproval(_ id: String) {
        guard !hasOSPermissionWait(id) else {return}
        if systemSafetyStates[id]?.notice.isPending == true { scheduleSystemSafety(id); return }
        guard !remoteInputStopped, !automationNeedsFreshScreen.contains(id), !hasBackgroundChildren(id), claudeParents[id] == nil, !automaticInputBusy(id),
              let session = sessions[id], session.agent != .shell, session.automatic,
              (session.agent == .agy ? agyHostSupportsAtomicPermit(agyScreenChannel(for: session), for: session) : session.channel.isScreen),
              !snapshot.paused,
              let state = screens[id], state.isCurrent, !state.attempted, state.scheduledID == nil,
              groupHookRisk[id] == nil, self.screenApprovalRisk(state.prompt,agent:session.agent,cwd:session.cwd) == nil else { return }
        let effectiveChannel = session.agent == .agy ? agyScreenChannel(for: session) : session.channel
        if session.agent == .codex, effectiveChannel == .terminalScreen, daemonScreenPrompt(state.prompt),
           (hasCodexApprovalConflict(session) || codexApprovalDaemon.deferScreen(id, prompt: state.prompt)) { return }
        if session.agent == .agy {
            if agyPersistenceDirty { scheduleAgyPersistenceRetry() }
            guard !isAgyGloballyHeld, agyUnconfirmedReceipts.count < 200,
                  !session.cwd.isEmpty, state.prompt.verifiedServerCommandCWD == session.cwd,
                  let conversation = session.providerID ?? agyEvents[id]?.conversationId,
                  isAgySessionClean(id, conversation: conversation),
                  !hasActiveAgyHookGuard(conversation: conversation),
                  !hasAgyReservation(sessionID: id, requestIdentity: state.prompt.requestIdentity) else { return }
        }
        if state.prompt.serverVerifiedFence,
           validFencedCodexVerification(for: id, generation: state.generation, dialogIdentity: state.prompt.identity) == nil {
            clearFencedCodexVerification(id)
            requestApprovalScreen(session)
            return
        }
        if let receipt = childApprovalReceipts[id] {
            if receipt.matches(state.prompt) || !state.prompt.hasRequestBoundary {
                let detail = "이 승인 요청은 이미 입력을 시도했습니다. 원래 터미널에서 결과를 확인해주세요."
                screens[id]?.attempted = true
                screens[id]?.reviewDetail = detail
                sessions[id]?.pendingInTerminal = true
                sessions[id]?.activityDetail = detail
                return
            }
            clearChildApprovalReceipt(id)
        }
        let scheduledRevision = revision
        let scheduledID = UUID()
        screens[id]?.scheduledID = scheduledID
        let reader = terminalProcessReader
        automationRuntime.launch(id, screenApproval: true, onFinish: { [weak self] in
            if self?.screens[id]?.scheduledID == scheduledID { self?.screens[id]?.scheduledID = nil }
        }) { [weak self] epoch in
            if let retryAfter = state.retryAfter {
                let delay = retryAfter.timeIntervalSinceNow
                if delay > 0 { do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return } }
            }
            guard let self else { return }
            @MainActor func stillScheduled() -> Bool {
                guard !Task.isCancelled, self.automationRuntime.epoch(id) == epoch,
                      let pending = self.screens[id], pending.scheduledID == scheduledID,
                      pending.isCurrent, !pending.attempted, pending.generation == state.generation,
                      pending.prompt.requestIdentity == state.prompt.requestIdentity else { return false }
                return true
            }
            guard stillScheduled() else { return }
            let checkTargetTab = effectiveChannel == .terminalScreen
            let inputHeld = await self.approvalInputHasPriority(id, generation: state.generation, backgroundOnly: checkTargetTab)
            guard stillScheduled() else { return }
            if inputHeld {
                self.rescheduleHeldScreenApproval(id, scheduledID: scheduledID)
                return
            }
            var verifiedAgyContext: (conversation: String, parsed: AgyParsedDialog, pending: AgyTranscript.PendingApproval)? = nil
            if session.agent == .agy {
                let locate = self.agyProcessConversation
                let lookup = self.agyPendingApproval
                let readCWD = self.agyProcessCWD
                let expectedConversation = session.providerID ?? self.agyEvents[id]?.conversationId
                let expectedCWD = session.cwd
                guard let expectedConversation, !expectedCWD.isEmpty,
                      let parsed = AgyCommandDialog.parse(state.raw) else { return }
                let checked: (String?, String?, AgyTranscript.PendingApproval?) = await Task.detached(priority: .userInitiated) {
                    let original = locate(session.pid, session.started)
                    let liveCWD = readCWD(session.pid)
                    guard let original, original == expectedConversation, liveCWD == expectedCWD else { return (original, liveCWD, nil) }
                    return (original, liveCWD, lookup(original, parsed))
                }.value
                guard let original = checked.0, original == expectedConversation,
                      checked.1 == expectedCWD,
                      let latestSession = self.sessions[id],
                      latestSession.cwd == expectedCWD,
                      (latestSession.providerID ?? self.agyEvents[id]?.conversationId) == original,
                      self.isAgySessionClean(id, conversation: original),
                      !self.hasActiveAgyHookGuard(conversation: original),
                      self.agyScreenChannel(for: latestSession) == effectiveChannel,
                      self.agyHostSupportsAtomicPermit(effectiveChannel, for: latestSession),
                      !self.isAgyGloballyHeld, self.agyUnconfirmedReceipts.count < 200,
                      let pending = checked.2,
                      state.prompt.requestIdentity == "agy:\(original):\(pending.step):\(pending.callIndex)",
                      state.prompt.verifiedServerCommand == pending.command,
                      state.prompt.verifiedServerCommandCWD == expectedCWD else { return }
                verifiedAgyContext = (original, parsed, pending)
            }
            guard stillScheduled() else { return }
            // A different command can have an identical clipped frame. After
            // waiting for typing, bind this dispatch to the same pending item
            // and full command, then run the usual process and input checks.
            var confirmedClip: UUID?
            if state.prompt.scrollingCodexCommand?.hasClippedCommand == true {
                guard let prior = self.validFencedCodexVerification(for: id, generation: state.generation,
                          dialogIdentity: state.prompt.identity), let check = self.codexQueue.corroborateFencedApproval else { return }
                let fresh = try? await check(prior.target, session.cwd, state.prompt)
                guard stillScheduled(), self.verifiedFencedCodexApprovals[id]?.token == prior.token else { return }
                guard let fresh, fresh == prior.verification,
                      let command = fresh.serverCommand, let original = prior.verification.serverCommand,
                      command.utf8.elementsEqual(original.utf8) else {
                    self.clearFencedCodexVerification(id)
                    self.fencedCodexCheckCooldown[id] = (state.generation, state.prompt.identity, Date().addingTimeInterval(5))
                    self.requestApprovalScreen(session)
                    return
                }
                confirmedClip = prior.token
            }
            guard stillScheduled() else { return }
            let live = try? await Task.detached(priority: .userInitiated) { try reader(session.tty, session.pid) }.value
            guard stillScheduled() else { return }
            let heldAfterRead = await self.approvalInputHasPriority(id, generation: state.generation, backgroundOnly: checkTargetTab)
            if heldAfterRead {
                self.rescheduleHeldScreenApproval(id, scheduledID: scheduledID)
                return
            }
            let process = live?.first { $0.pid == session.pid }
            let matchesOriginal = process.map {
                $0.started == session.started && $0.agent == session.agent && "/dev/" + $0.tty == session.tty
            } == true
            guard !Task.isCancelled, self.automationRuntime.epoch(id) == epoch, !self.automationNeedsFreshScreen.contains(id),
                  !self.hasOSPermissionWait(id),self.revision == scheduledRevision, !self.snapshot.paused, !self.automaticInputBusy(id), self.sessions[id]?.automatic == true,
                  let liveSession = self.sessions[id],
                  liveSession.channel == session.channel,
                  liveSession.bridgeID == session.bridgeID,
                  liveSession.terminalID == session.terminalID,
                  liveSession.screenHandle == session.screenHandle,
                  (session.agent != .agy || (liveSession.cwd == session.cwd && self.agyScreenChannel(for: liveSession) == effectiveChannel && self.agyHostSupportsAtomicPermit(effectiveChannel, for: liveSession))),
                  let current = self.screens[id], current.isCurrent, !current.attempted,
                  current.scheduledID == scheduledID,
                  current.generation == state.generation,
                  current.prompt.requestIdentity == state.prompt.requestIdentity,
                  (!current.prompt.serverVerifiedFence || self.validFencedCodexVerification(for: id, generation: current.generation, dialogIdentity: current.prompt.identity) != nil),
                  self.groupHookRisk[id] == nil, self.screenApprovalRisk(current.prompt,agent:session.agent,cwd:session.cwd) == nil,
                  matchesOriginal, process?.isForeground == true else {
                if !Task.isCancelled, self.automationRuntime.epoch(id) == epoch,
                   !self.remoteInputStopped, !self.snapshot.paused, !self.hasOSPermissionWait(id),
                   let currentSession = self.sessions[id], currentSession.phase != .ended,
                   currentSession.automatic, currentSession.channel == session.channel,
                   currentSession.bridgeID == session.bridgeID, currentSession.terminalID == session.terminalID,
                   currentSession.screenHandle == session.screenHandle,
                   (session.agent != .agy || (currentSession.cwd == session.cwd && self.agyScreenChannel(for: currentSession) == effectiveChannel && self.agyHostSupportsAtomicPermit(effectiveChannel, for: currentSession))),
                   let current = self.screens[id], current.isCurrent, !current.attempted,
                   current.scheduledID == scheduledID,
                   current.generation == state.generation,
                   current.prompt.requestIdentity == state.prompt.requestIdentity,
                   self.groupHookRisk[id] == nil,
                   self.screenApprovalRisk(current.prompt, agent: currentSession.agent, cwd: currentSession.cwd) == nil {
                    if current.prompt.serverVerifiedFence,
                       self.validFencedCodexVerification(for: id, generation: current.generation, dialogIdentity: current.prompt.identity) == nil {
                        self.clearFencedCodexVerification(id)
                        self.requestApprovalScreen(currentSession)
                    } else if self.automationNeedsFreshScreen.contains(id) {
                        self.requestApprovalScreen(currentSession)
                    } else if self.automaticInputBusy(id) {
                        self.requestApprovalScreen(currentSession)
                    } else if process == nil || (matchesOriginal && (process?.isForeground == false || self.revision != scheduledRevision)) {
                        // A partial process snapshot or temporary foreground job can
                        // outlast the last redraw. No write has started. Revalidate
                        // from scratch, never retry against a reused PID or a new tab.
                        let attempts = (self.screens[id]?.transientRetryCount ?? 0) + 1
                        self.screens[id]?.transientRetryCount = attempts
                        let backoff = min(16.0, 0.5 * pow(2.0, Double(min(attempts - 1, 5))))
                        self.rescheduleHeldScreenApproval(id, scheduledID: scheduledID, delay: backoff)
                    }
                }
                return
            }
            let activeFencedVerification: VerifiedFencedCodexApproval?
            if current.prompt.serverVerifiedFence {
                guard let verified = self.validFencedCodexVerification(for: id, generation: current.generation, dialogIdentity: current.prompt.identity),
                      current.prompt.scrollingCodexCommand?.hasClippedCommand != true || confirmedClip == verified.token else {
                    self.clearFencedCodexVerification(id)
                    self.requestApprovalScreen(session)
                    return
                }
                activeFencedVerification = verified
            } else {
                activeFencedVerification = nil
            }
            let host = ScreenHost(channel: effectiveChannel)
            var activeAgyLease: AgyApprovalLease? = nil
            if session.agent == .agy {
                guard let agy = verifiedAgyContext,
                      !self.isAgyGloballyHeld, self.agyUnconfirmedReceipts.count < 200,
                      self.isAgySessionClean(id, conversation: agy.conversation),
                      !self.hasActiveAgyHookGuard(conversation: agy.conversation),
                      current.prompt.verifiedServerCommandCWD == session.cwd,
                      !self.hasAgyReservation(sessionID: id, requestIdentity: current.prompt.requestIdentity) else { return }
                let hasHostAdapter = host.flatMap { self.screenAdapters[$0] } != nil
                let hasVSCodePeer = effectiveChannel == .vscodeScreen && self.agyVSCodeTerminalSupportsPermit(for: session)
                guard hasHostAdapter || hasVSCodePeer else { return }
                let locate = self.agyProcessConversation
                let lookup = self.agyPendingApproval
                let readCWD = self.agyProcessCWD
                let globalHold = self.agyGlobalHold
                let guardedConversations = self.agyActiveGuardedConversations
                let expectedPID = session.pid, expectedStarted = session.started, expectedCWD = session.cwd, expectedTTY = session.tty
                let expectedConv = agy.conversation, expectedParsed = agy.parsed, expectedPending = agy.pending
                let lease = AgyApprovalLease(expiresAt: Date().addingTimeInterval(10)) {
                    guard !globalHold.isHeld,
                          !guardedConversations.contains(expectedConv),
                          locate(expectedPID, expectedStarted) == expectedConv,
                          readCWD(expectedPID) == expectedCWD else { return false }
                    guard let liveRecords = try? reader(expectedTTY, expectedPID),
                          liveRecords.contains(where: {
                              $0.pid == expectedPID && $0.started == expectedStarted && $0.agent == .agy
                                  && "/dev/" + $0.tty == expectedTTY && $0.isForeground
                          }) else { return false }
                    return lookup(expectedConv, expectedParsed) == expectedPending
                }
                if effectiveChannel == .vscodeScreen {
                    // Perform final ownership/CWD/transcript revalidation off-MainActor AFTER reader & typing guard,
                    // then synchronously re-check user input priority & live state on MainActor before permit creation and peer.send.
                    let revalidated = await Task.detached(priority: .userInitiated) { lease.isValid() }.value
                    guard !Task.isCancelled else { return }
                    if self.userInputHasPriority(id) {
                        self.rescheduleHeldScreenApproval(id, scheduledID: scheduledID)
                        return
                    }
                    guard revalidated,
                          self.automationRuntime.epoch(id) == epoch,
                          !self.remoteInputStopped, !self.snapshot.paused,
                          !self.automationNeedsFreshScreen.contains(id),
                          !self.hasOSPermissionWait(id), !self.automaticInputBusy(id),
                          self.revision == scheduledRevision,
                          let freshSession = self.sessions[id], freshSession.phase != .ended,
                          freshSession.automatic,
                          freshSession.channel == session.channel,
                          freshSession.bridgeID == session.bridgeID,
                          freshSession.terminalID == session.terminalID,
                          freshSession.cwd == session.cwd,
                          self.agyScreenChannel(for: freshSession) == .vscodeScreen,
                          self.agyVSCodeTerminalSupportsPermit(for: freshSession),
                          !self.isAgyGloballyHeld,
                          self.agyUnconfirmedReceipts.count < 200,
                          self.isAgySessionClean(id, conversation: agy.conversation),
                          !self.hasActiveAgyHookGuard(conversation: agy.conversation),
                          let freshScreen = self.screens[id], freshScreen.isCurrent, !freshScreen.attempted,
                          freshScreen.scheduledID == scheduledID,
                          freshScreen.generation == state.generation,
                          freshScreen.prompt.requestIdentity == current.prompt.requestIdentity,
                          freshScreen.prompt.verifiedServerCommandCWD == session.cwd,
                          ScreenTextEquality.identical(freshScreen.raw, current.raw),
                          !self.hasAgyReservation(sessionID: id, requestIdentity: current.prompt.requestIdentity),
                          self.groupHookRisk[id] == nil,
                          self.screenApprovalRisk(freshScreen.prompt, agent: .agy, cwd: session.cwd) == nil else { return }
                }
                activeAgyLease = lease
            }
            self.screens[id]?.attempted = true; self.screens[id]?.scheduledID = nil; self.screens[id]?.dispatchID = scheduledID
            self.screens[id]?.transientRetryCount = 0
            var event = AuditEvent(sessionID: id, summary: current.prompt.summary, outcome: "승인 시도 · 결과 미확인", source: "\(host?.title ?? "VS Code") 화면",
                context: AuditContext(session: session), request: session.agent == .codex ? current.prompt.dialog : current.prompt.summary)
            guard self.log(event) else {
                self.sessions[id]?.pendingInTerminal = true
                self.sessions[id]?.activityDetail = "승인 내역을 저장하지 못했습니다. 터미널에서 요청을 확인해주세요."
                self.screens[id]?.reviewDetail = self.sessions[id]?.activityDetail
                self.publish(); return
            }
            if session.agent == .agy {
                guard self.reserveAgyApproval(sessionID: id, requestIdentity: current.prompt.requestIdentity, dispatchID: scheduledID) else {
                    self.sessions[id]?.pendingInTerminal = true
                    self.sessions[id]?.activityDetail = "승인 예약을 저장하지 못했습니다. 터미널에서 요청을 확인해주세요."
                    self.screens[id]?.reviewDetail = self.sessions[id]?.activityDetail
                    self.publish(); return
                }
            }
            if let host, let adapter = self.screenAdapters[host] {
                if let lease = activeAgyLease, let agy = verifiedAgyContext {
                    self.agyActiveLeases.removeValue(forKey: id)?.lease.revoke()
                    self.agyActiveLeases[id] = (agy.conversation, state.generation, PromptDetector.fingerprint(current.raw), session.cwd, current.prompt.requestIdentity, lease)
                }
                self.automaticInputSessions.insert(id)
                defer {
                    if let lease = activeAgyLease, self.agyActiveLeases[id]?.lease == lease {
                        self.agyActiveLeases.removeValue(forKey: id)?.lease.revoke()
                    }
                    self.automaticInputSessions.remove(id); self.scheduleScreenApproval(id)
                }
                let job = live?.first { $0.pid == session.pid && $0.started == session.started }.map { agent in
                    (live ?? []).filter { $0.tty == agent.tty && $0.processGroup == agent.processGroup }.map(\.pid)
                } ?? []
                let raw = current.raw, kind = session.agent
                let childDialog = kind == .codex && CodexChildApprovalNavigation.requiresNavigation(raw, serverVerified: current.prompt.serverVerifiedFence)
                var target = ScreenTarget(tty: session.tty, handle: session.screenHandle, jobPIDs: job,
                    sourcePID: session.pid, sourceStarted: session.started,
                    sourceIdentity: childDialog && host == .terminal ? self.terminalInputIdentity(session.pid) : nil)
                target.fencedApprovalLease = activeFencedVerification?.lease
                target.agyApprovalLease = activeAgyLease
                do {
                    let delivery: TerminalDelivery
                    var navigatedChild: CodexChildApprovalNavigation.Outcome?
                    if childDialog {
                        if let receipt = CodexChildApprovalNavigation.Receipt(prompt: current.prompt) {
                            try self.setChildApprovalReceipt(receipt, for: id)
                        }
                        let requiredFencedToken = activeFencedVerification?.token
                        let requiredDialogIdentity = current.prompt.identity
                        let requiredGeneration = current.generation
                        let navigation = try await CodexChildApprovalNavigation.approve(target: target, initial: raw,
                            parentThreadID: session.codexApprovalBinding?.threadID, adapter: adapter, host: host, valid: { [weak self] in
                                guard let self else { return false }
                                let records = try? await Task.detached { try reader(session.tty, session.pid) }.value
                                return await self.codexChildNavigationValid(session, epoch: epoch, records: records,
                                    fencedToken: requiredFencedToken, fencedGeneration: requiredGeneration, fencedDialogIdentity: requiredDialogIdentity)
                            })
                        delivery = navigation.delivery; navigatedChild = navigation
                        if self.automationRuntime.epoch(id) == epoch { self.clearChildApprovalReceipt(id) }
                    } else {
                        delivery = try await adapter.dispatchApproval(host, target: target, screen: raw, agent: kind)
                    }
                    if Task.isCancelled || self.automationRuntime.epoch(id) != epoch {
                        if delivery == .sent {
                            self.finalizeAgyReservation(sessionID: id, dispatchID: scheduledID, delivered: true)
                        } else {
                            _ = self.releaseAgyReservation(sessionID: id, dispatchID: scheduledID)
                        }
                        event.outcome = delivery == .sent ? "초기화 전 승인 입력 전달" : "초기화 전 입력 미전달 · 새 화면 확인 (\(delivery.rawValue))"
                        self.log(event); return
                    }
                    if delivery == .sent {
                        self.finalizeAgyReservation(sessionID: id, dispatchID: scheduledID, delivered: true)
                    }
                    if childDialog && delivery == .agentMissing {
                        self.requireApprovalReview(id, dispatchID: scheduledID, generation: state.generation,
                            requestIdentity: current.prompt.requestIdentity, detail: "하위 승인창을 연 Codex 프로세스를 확인하지 못했습니다. 원래 터미널을 확인해주세요.")
                    } else if delivery != .sent {
                        self.retryUnsentApproval(id, dispatchID: scheduledID, generation: state.generation, delivery: delivery)
                    }
                    if delivery == .screenChanged, self.screens[id]?.attempted == false {
                        await self.refreshRejectedApproval(session,target:target,generation:state.generation,
                            requestIdentity:current.prompt.requestIdentity,epoch:epoch,read:adapter.validationScreens ?? adapter.screens)
                    }
                    if delivery == .sent {
                        self.watchDeliveredApproval(id, dispatchID: scheduledID, generation: state.generation,
                            requestIdentity: state.prompt.requestIdentity, dispatchedAt: event.date)
                    }
                    if let navigation = navigatedChild, navigation.delivery == .sent {
                        let result: String
                        if navigation.confirmedFromOverlay { result = "승인 입력 전달" }
                        else { result = navigation.approved ? "원래 대화에서 승인 입력 전달" : "처리된 승인창 정리" }
                        event.outcome = navigation.nextRequestVisible ? result + " · 다음 승인창 확인" : result
                        self.requestApprovalScreen(session)
                    } else if delivery == .inputHeld {
                        event.outcome = self.screens[id]?.dispatchID == scheduledID
                            ? (self.screens[id]?.reviewDetail ?? "승인 입력 미전달") : "승인 입력 미전달 · 원래 탭의 사용자 입력 대기"
                    } else {
                        event.outcome = delivery == .sent ? "승인 입력 전달" : "입력 미전달 · 새 화면 확인 (\(delivery.rawValue))"
                    }
                    self.log(event)
                } catch is AutomationIPC.InputNotStarted {
                    if childDialog, self.screens[id]?.dispatchID == scheduledID { self.clearChildApprovalReceipt(id) }
                    self.retryUnsentApproval(id,dispatchID:scheduledID,generation:state.generation,delivery:nil)
                    event.outcome = self.screens[id]?.dispatchID == scheduledID
                        ? (self.screens[id]?.reviewDetail ?? "승인 입력 미전달") : "승인 입력 미전달 · 연결이 비면 자동 재시도"
                    self.log(event)
                } catch {
                    self.finalizeAgyReservation(sessionID: id, dispatchID: scheduledID, delivered: false)
                    if Task.isCancelled || self.automationRuntime.epoch(id) != epoch {
                        event.outcome = "초기화 전 입력 확인 필요: \(error.localizedDescription)"
                        self.log(event); return
                    }
                    self.requireApprovalReview(id, dispatchID: scheduledID, generation: state.generation, requestIdentity: state.prompt.requestIdentity,
                        detail: "승인 입력 결과를 확인하지 못했습니다. 터미널을 확인해주세요.")
                    event.outcome = "입력 확인 필요: \(error.localizedDescription)"; self.log(event)
                }
            } else if effectiveChannel == .vscodeScreen, let peerID = session.bridgeID, let peer = self.peers[peerID], let terminalID = session.terminalID {
                let actionID = UUID().uuidString
                var payload: JSONObject = ["method": "approve", "id": actionID, "terminalID": terminalID, "fingerprint": current.prompt.fingerprint, "dialog": current.prompt.dialog, "agent": session.agent.rawValue, "answer": current.prompt.answer, "generation": String(state.generation.dropFirst(peerID.count + 1))]
                let now = Date()
                var actionExpiresAt = now.addingTimeInterval(2)
                if session.agent == .agy {
                    guard let lease = activeAgyLease, let agy = verifiedAgyContext,
                          self.agyVSCodeTerminalSupportsPermit(for: session) else {
                        _ = self.releaseAgyReservation(sessionID: id, dispatchID: scheduledID)
                        return
                    }
                    let permit: TerminalApprovalPermit
                    do {
                        permit = try TerminalApprovalPermit()
                    } catch {
                        _ = self.releaseAgyReservation(sessionID: id, dispatchID: scheduledID)
                        self.requireApprovalReview(id, dispatchID: scheduledID, generation: state.generation, requestIdentity: state.prompt.requestIdentity,
                            detail: "VS Code 승인 허가를 준비하지 못했습니다. 터미널에서 확인해주세요.")
                        event.outcome = "승인 허가 준비 실패 · 터미널 확인 필요"; self.log(event)
                        self.publish(); return
                    }
                    // Pure lock check on MainActor (ownership/CWD/transcript already verified off-MainActor above),
                    // capping action expiry at the original lease deadline.
                    actionExpiresAt = min(actionExpiresAt, lease.expiresAt)
                    guard !self.isAgyGloballyHeld, actionExpiresAt > now, lease.attach(permit), lease.isActive(now: now) else {
                        lease.detach(permit)
                        _ = permit.revoke()
                        _ = self.releaseAgyReservation(sessionID: id, dispatchID: scheduledID)
                        self.retryUnsentApproval(id, dispatchID: scheduledID, generation: state.generation, delivery: .screenChanged)
                        event.outcome = "입력 미전달 · 새 화면 확인 (screenChanged)"; self.log(event)
                        self.publish(); return
                    }
                    self.agyActiveLeases.removeValue(forKey: id)?.lease.revoke()
                    self.agyActiveLeases[id] = (agy.conversation, state.generation, PromptDetector.fingerprint(current.raw), session.cwd, current.prompt.requestIdentity, lease)
                    self.agyVSCodePermits[actionID] = (id, agy.conversation, lease, permit)
                    payload["permit"] = permit.path
                }
                payload["expiresAt"] = actionExpiresAt.timeIntervalSince1970 * 1000
                self.pendingActions[actionID] = (id, event, peerID, scheduledID, state.generation, state.prompt.requestIdentity)
                let sent = peer.send(payload)
                if sent { self.watchApprovalAcknowledgement(actionID) }
                else {
                    self.releaseAgyVSCodePermit(actionID: actionID)
                    _ = self.releaseAgyReservation(sessionID: id, dispatchID: scheduledID)
                    self.pendingActions.removeValue(forKey: actionID)
                    self.requireApprovalReview(id, dispatchID: scheduledID, generation: state.generation, requestIdentity: state.prompt.requestIdentity,
                        detail: "VS Code로 승인 입력을 전달하지 못했습니다. 터미널 연결을 확인해주세요.")
                    event.outcome = "연결 끊김 · 입력 확인 필요"; self.log(event)
                }
            }
            self.publish()
        }
    }

    private func codexChildNavigationValid(_ original: AgentSession, epoch: UInt64, records: [ProcessRecord]?,
                                           fencedToken: UUID? = nil, fencedGeneration: String? = nil, fencedDialogIdentity: String? = nil) async -> Bool {
        let held = await userInputHasPriority(original.id, backgroundOnly: original.channel == .terminalScreen)
        guard !remoteInputStopped, !snapshot.paused, !held, !automationNeedsFreshScreen.contains(original.id),
              !hasOSPermissionWait(original.id), !codexAccountInputHeld(original.id),
              automationRuntime.epoch(original.id) == epoch,
              let current = sessions[original.id], current.automatic, current.phase != .ended,
              current.pid == original.pid, current.started == original.started, current.tty == original.tty,
              current.channel == original.channel, current.screenHandle == original.screenHandle,
              current.cwd == original.cwd, current.codexApprovalBinding?.threadID == original.codexApprovalBinding?.threadID else { return false }
        if let fencedToken {
            guard let fencedGeneration, let fencedDialogIdentity,
                  let verified = validFencedCodexVerification(for: original.id, generation: fencedGeneration, dialogIdentity: fencedDialogIdentity),
                  verified.token == fencedToken else { return false }
        }
        return records?.contains { $0.pid == original.pid && $0.started == original.started && $0.agent == .codex
            && "/dev/" + $0.tty == original.tty && $0.isForeground } == true
    }

    /// A proven non-write may mean a bulk monitor frame has lagged behind the
    /// original. Re-read only that target; never replay a sent/uncertain input.
    private func refreshRejectedApproval(_ original:AgentSession,target:ScreenTarget,generation:String,
        requestIdentity:String,epoch:UInt64,read:@escaping @Sendable([ScreenTarget]) throws->TerminalSnapshot) async {
        let id=original.id,startedAt=Date(),reader=singleProcessReader
        guard let before=remoteObservedScreens[id] else{return}
        let worker=Task.detached(priority:.userInitiated) {() throws -> (String,ScreenAnalysis)? in
            func stillOriginal() throws -> Bool {
                try Task.checkCancellation()
                return try reader(original.pid).contains{$0.pid==original.pid && $0.started==original.started && $0.agent==original.agent && "/dev/"+$0.tty==original.tty && $0.isForeground}
            }
            guard try stillOriginal() else{return nil}
            let snapshot=try read([target]),frames=snapshot.screens.filter{$0.tty==original.tty}
            guard frames.count==1,!snapshot.failures.contains(where:{$0.tty==nil || $0.tty==original.tty}),try stillOriginal() else{return nil}
            let raw=frames[0].contents
            return (raw,ScreenAnalysis(raw:raw,agent:original.agent))
        }
        do {
            let value=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
            guard let value else { return }
            let effectiveChannel = original.agent == .agy ? agyScreenChannel(for: original) : original.channel
            let inputHeld = await userInputHasPriority(id, backgroundOnly: effectiveChannel == .terminalScreen)
            guard !Task.isCancelled,automationRuntime.epoch(id)==epoch,!remoteInputStopped,!snapshot.paused,
                  !automationNeedsFreshScreen.contains(id),!inputHeld,sessions[id]?.automatic==true,
                  sessions[id]?.pid==original.pid,sessions[id]?.started==original.started,sessions[id]?.tty==original.tty,
                  sessions[id]?.channel==original.channel,sessions[id]?.screenHandle==original.screenHandle,
                  screens[id]?.generation==generation,screens[id]?.prompt.requestIdentity==requestIdentity,
                  screens[id]?.attempted==false,let observed=remoteObservedScreens[id],
                  observed.observedAt<=startedAt || (observed.generation==before.generation && ScreenTextEquality.identical(observed.raw,before.raw)) else{return}
            // Unchanged monitor ticks are not newer content. They must not
            // starve a slower original read; a changed frame still wins.
            receiveScreen(sessionID:id,raw:value.0,generation:generation,source:effectiveChannel,at:Date(),
                precomputed:value.1,screenContentsUnchanged:false)
        } catch {
            // A failed read does not authorize input. The existing non-write
            // backoff and normal monitor remain responsible for another check.
        }
    }
}
