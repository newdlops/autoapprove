import Foundation
import Darwin
import CoreGraphics

public struct TerminalProfileTabLayout: Codable, Equatable, Sendable {
    public var window:UUID
    public var windowOrder:Int
    public var tabOrder:Int
    public var selected:Bool
    public var settingsName:String?
    public var customTitle:String?
    public var bounds:TerminalWindowBounds?
    public var sourceProcess: TerminalProcessIdentity?
    public var sourceWindowID: UInt32?
    public var sourceTTY: String?
    public init(window:UUID,windowOrder:Int,tabOrder:Int,selected:Bool=false,settingsName:String?=nil,customTitle:String?=nil,bounds:TerminalWindowBounds?=nil) {
        self.window=window;self.windowOrder=windowOrder;self.tabOrder=tabOrder;self.selected=selected;self.settingsName=settingsName;self.customTitle=customTitle;self.bounds=bounds
    }
    public func validated() throws -> Self {
        guard bounds.map({ $0.profileRect != nil }) ?? true, (0..<512).contains(windowOrder),(0..<4096).contains(tabOrder),
              [settingsName,customTitle].allSatisfy({value in value.map {$0.count<=256 && !$0.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)} ?? true}),
              settingsName.map({!$0.isEmpty}) ?? true,
              (sourceWindowID == nil && sourceTTY == nil) || ((sourceWindowID ?? 0) > 0 && sourceTTY.map(TerminalProfileLauncher.validTTY) == true) else {throw AppError.message("Terminal의 창·탭 순서와 설정 프로필을 확인해주세요.")}
        return self
    }
    public var label:String {"창 \(windowOrder+1) · 탭 \(tabOrder+1)"+(selected ? " · 선택 탭":"")}
}

public struct TerminalProfileEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Host: String, Codable, Sendable, CaseIterable { case terminal, iterm }
    public var id: UUID
    public var title: String
    public var agent: String
    public var cwd: String
    public var conversationID: String
    /// The previous ID is retained when recovering an empty session into a new thread.
    public var recoveredFromConversationID: String?
    public var clearedConversationID: String?
    public var providerHome: String?
    public var host: Host
    public var terminalTab:TerminalProfileTabLayout?
    public var usesProfileReasoningEffort: Bool?
    public var executionSettings: TerminalProfileExecutionSettings?
    public init(id: UUID = UUID(), title: String, agent: String, cwd: String, conversationID: String,
                providerHome: String? = nil, host: Host = .terminal,terminalTab:TerminalProfileTabLayout?=nil, executionSettings: TerminalProfileExecutionSettings? = nil) {
        self.id=id; self.title=title; self.agent=agent; self.cwd=cwd; self.conversationID=conversationID
        self.providerHome=providerHome; self.host=host;self.terminalTab=terminalTab
        self.executionSettings = executionSettings
        self.usesProfileReasoningEffort = executionSettings?.reasoningEffort == nil ? nil : true
    }
    public var resumesConversation:Bool {!conversationID.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}
    public var key: String {
        let conversation=conversationID.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        return agent+"\n"+(providerHome ?? "")+"\n"+(conversation.isEmpty ? "new\n"+cwd+"\n"+id.uuidString.lowercased():conversation)
    }
    public var terminalTabSummary:String {
        guard host == .terminal else {return ""}
        return (terminalTab?.label ?? "한 창의 탭으로 복원")+(terminalTab?.settingsName.map {" · 설정: "+$0} ?? "")
    }
    public func validated() throws -> Self {
        let conversation=conversationID.trimmingCharacters(in:.whitespacesAndNewlines)
        guard ["codex","claude","agy"].contains(agent) else {throw AppError.message("CLI 종류는 Codex, Claude Code 또는 Antigravity를 선택해주세요.")}
        guard Self.path(cwd) else {throw AppError.message("작업 폴더의 전체 경로를 입력해주세요.")}
        guard providerHome.map(Self.path) ?? true else {throw AppError.message("CLI 설정 폴더의 전체 경로를 확인해주세요.")}
        guard conversation.isEmpty || UUID(uuidString:conversation) != nil else {throw AppError.message("대화 ID를 입력할 때는 UUID 형식을 사용해주세요. 비워 두면 새 CLI를 엽니다.")}
        guard title.count<=256,!title.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else {throw AppError.message("프로필 항목 이름은 줄바꿈 없이 256자까지 입력해주세요.")}
        var copy=self;copy.conversationID=UUID(uuidString:conversation)?.uuidString.lowercased() ?? "";copy.terminalTab=try terminalTab?.validated()
        if copy.agent != "codex" || copy.clearedConversationID != copy.conversationID { copy.clearedConversationID = nil }
        copy.recoveredFromConversationID = copy.recoveredFromConversationID.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        copy.executionSettings = try executionSettings?.validated(agent: agent)
        if copy.executionSettings?.isEmpty == true { copy.executionSettings = nil }
        return copy
    }
    static func path(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !value.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
    }
    public func resumeCommand(nativeRuntimeRoot:String?=nil) throws -> String {
        try TerminalProfileExecutionSettingsReader.refreshed([self])[0].resumeCommand(nativeRuntimeRoot:nativeRuntimeRoot,bundledRuntime:nil)
    }
    func resumeCommand(nativeRuntimeRoot:String?,bundledRuntime:CodexBundledRuntime.Installation?,compatibleCLI:CodexCLIContext?=nil,standalone:Bool=false) throws -> String {
        let entry=try validated()
        guard !standalone || (entry.agent == "codex" && !entry.resumesConversation && (bundledRuntime != nil || compatibleCLI != nil)) else {
            throw AppError.message("독립 실행은 검증된 공식 Codex의 새 대화에만 사용할 수 있습니다.")
        }
        if let bundledRuntime {
            guard entry.agent == "codex" else {throw AppError.message("Codex 실행 환경을 확인해주세요.")}
            try bundledRuntime.verifyUnchanged()
        }
        if let compatibleCLI {
            guard entry.agent == "codex",bundledRuntime==nil else {throw AppError.message("Codex 복원 실행 환경을 확인해주세요.")}
            try compatibleCLI.verifyUnchanged()
        }
        var arguments=["env"]
        guard nativeRuntimeRoot==nil else {throw AppError.message("공식 Codex는 전용 제어 등록 경로를 사용하지 않습니다.")}
        if entry.agent == "codex" {arguments += ["-u","AUTOAPPROVE_NATIVE_RUNTIME_ROOT","-u","AUTOAPPROVE_SELECTED_TRANSITION_SOCKET"]}
        if entry.agent == "claude", entry.providerHome == nil { arguments += ["-u", "CLAUDE_CONFIG_DIR"] }
        if entry.agent != "agy", let home=entry.providerHome {arguments.append((agent == "codex" ? "CODEX_HOME":"CLAUDE_CONFIG_DIR")+"="+home)}
        if let searchPath=compatibleCLI?.environment["PATH"] {arguments.append("PATH="+searchPath)}
        if entry.agent == "claude" { arguments += [ClaudePromptBridge.key + "=" + ClaudePromptBridge.channel(AppPaths()).path, ClaudePromptBridge.disableFeedbackSurvey] }
        arguments.append(compatibleCLI?.executable ?? bundledRuntime?.executable ?? agent)
        if bundledRuntime != nil || compatibleCLI != nil {
            arguments += standalone ? ["-c","features.daemon_auto_start=false"]:["--remote","unix://"]
        }
        if entry.resumesConversation {arguments += [agent == "codex" ? "resume":agent == "agy" ? "--conversation":"--resume",entry.conversationID]}
        if entry.agent == "claude" { arguments += ["--plugin-dir", ClaudePromptBridge.plugin.path] }
        arguments += try entry.executionSettings?.arguments(agent: entry.agent) ?? []
        return "cd -- "+HookInstaller.quote(entry.cwd)+" && "+arguments.map(HookInstaller.quote).joined(separator:" ")
    }
}

public struct TerminalSessionProfile: Codable, Equatable, Identifiable, Sendable {
    public var schema: Int = 4
    public var id: UUID
    public var name: String
    public var savedAt: Date
    public var entries: [TerminalProfileEntry]
    public var groups: [TerminalProfileGroup]?
    public init(id: UUID = UUID(), name: String, savedAt: Date = Date(), entries: [TerminalProfileEntry], groups:[TerminalProfileGroup]?=nil) {
        self.id=id;self.name=name;self.savedAt=savedAt;self.entries=entries;self.groups=groups
    }
    public func validatedForSaving(newCLIIDs:Set<UUID>) throws -> Self {
        guard newCLIIDs.isSubset(of:Set(entries.map(\.id))) else {throw AppError.message("새 CLI로 저장할 항목을 다시 확인해주세요.")}
        var profile=self
        for index in profile.entries.indices {
            if newCLIIDs.contains(profile.entries[index].id) {profile.entries[index].conversationID=""}
            else if !profile.entries[index].resumesConversation {
                throw AppError.message("이어갈 대화를 확인하지 못한 항목이 있습니다. 대화를 선택하거나 ‘새 CLI 실행’을 선택해주세요.")
            }
        }
        return try profile.validated()
    }
    public func validated() throws -> Self {
        var result=self; result.name=name.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (1...4).contains(schema),schema >= 2 || entries.allSatisfy({$0.terminalTab==nil}),schema >= 3 || groups == nil,
              schema >= 4 || entries.allSatisfy({ $0.executionSettings == nil }) else {throw AppError.message("이 프로필 파일 형식은 지원하지 않습니다. AutoApprove 버전을 확인해주세요.")}
        guard !result.name.isEmpty, result.name.count <= 80, !result.name.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains),
              savedAt.timeIntervalSince1970.isFinite, (1...128).contains(entries.count) else {
            throw AppError.message("프로필 이름은 1~80자, 세션은 1~128개로 저장해주세요.")
        }
        result.entries=try entries.map {try $0.validated()}
        if let groups {
            guard groups.count<=200,Set(groups.map { $0.group.id }).count==groups.count else {throw AppError.message("프로필의 그룹 목록이 중복되거나 너무 많습니다.")}
            result.groups=try groups.map {try $0.validated(entries:result.entries)}
        }
        guard Set(result.entries.map(\.id)).count == entries.count,Set(result.entries.map(\.key)).count == entries.count else {
            throw AppError.message("같은 대화가 프로필에 두 번 포함되어 있습니다.")
        }
        let groups=Dictionary(grouping:result.entries.filter {$0.host == .terminal && $0.terminalTab != nil},by:{$0.terminalTab!.window})
        var orders=Set<Int>()
        for group in groups.values {
            let tabs=group.map {$0.terminalTab!}
            guard Set(tabs.map(\.windowOrder)).count==1,orders.insert(tabs[0].windowOrder).inserted,
                  Set(tabs.map(\.tabOrder)).count==tabs.count,tabs.filter(\.selected).count<=1 else {
                throw AppError.message("같은 Terminal 창의 탭 순서·선택 정보가 겹칩니다. 현재 창을 다시 불러와주세요.")
            }
        }
        return result
    }
    public var terminalLayoutSummary:String {
        let tabs=entries.filter {$0.host == .terminal}
        guard !tabs.isEmpty else {return ""}
        let groups=Set(tabs.map {$0.terminalTab?.window.uuidString ?? "legacy"})
        return "Terminal 창 \(groups.count)개 · 탭 \(tabs.count)개"
    }
}

public struct TerminalProfileListing {
    public var profiles: [TerminalSessionProfile]
    public var warnings: [String]
}

public struct TerminalProfileStore: Sendable {
    public let directory: URL
    public static let maximumBytes=512*1024
    public init(directory: URL) {self.directory=directory}
    public func file(_ id: UUID) -> URL {directory.appendingPathComponent(id.uuidString.lowercased()+".autoapprove-profile.json",isDirectory:false)}
    public func prepare() throws {
        var info=stat()
        if lstat(directory.path,&info)==0 {
            guard info.st_mode&S_IFMT == S_IFDIR,info.st_uid == getuid() else {throw AppError.message("프로필 폴더의 소유자와 경로를 확인해주세요.")}
        } else {
            guard errno == ENOENT else {throw POSIXError(.EACCES)}
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        }
    }
    public func list() throws -> TerminalProfileListing {
        try prepare()
        let files=try profileFiles()
        guard files.count <= 200 else {throw AppError.message("프로필은 최대 200개까지 관리합니다. 파일을 정리해주세요.")}
        var profiles:[TerminalSessionProfile]=[],warnings:[String]=[]
        for url in files {
            do {
                let value=try Self.decode(Self.read(url))
                guard file(value.id).lastPathComponent == url.lastPathComponent else {throw AppError.message("파일 이름과 프로필 ID가 다릅니다.")}
                profiles.append(value)
            } catch {warnings.append(url.lastPathComponent+": "+error.localizedDescription)}
        }
        return TerminalProfileListing(profiles:profiles.sorted {$0.savedAt == $1.savedAt ? $0.name < $1.name : $0.savedAt > $1.savedAt},warnings:warnings)
    }
    private func profileFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
            .filter {$0.lastPathComponent.hasSuffix(".autoapprove-profile.json")}
    }
    @discardableResult public func save(_ profile: TerminalSessionProfile, expected: TerminalSessionProfile? = nil, openedEntries: [TerminalProfileEntry]? = nil) throws -> TerminalSessionProfile {
        try withWriteLock {
            if let expected {
                let current = try Self.decode(Self.read(file(profile.id)))
                let baseline = try Self.decode(Self.encode(expected))
                guard current.id == profile.id, baseline.id == profile.id else { throw Self.editConflict }
                if current != baseline {
                    guard let openedEntries else { throw Self.editConflict }
                    return try saveLocked(Self.mergingRefreshes(profile, openedEntries: openedEntries,
                                                               baseline: baseline, current: current))
                }
            }
            return try saveLocked(profile)
        }
    }
    private static var editConflict: AppError {
        .message("편집 중 다른 곳에서 프로필 구성이 변경되었습니다. 최신 프로필을 다시 열어주세요.")
    }

    private static func mergingRefreshes(_ draft: TerminalSessionProfile, openedEntries: [TerminalProfileEntry],
                                         baseline: TerminalSessionProfile, current: TerminalSessionProfile) throws -> TerminalSessionProfile {
        // Autosave and recovery update an entry in place and project its identity into linked groups.
        // A second editor changing the structure still gets optimistic concurrency protection.
        var refreshed = baseline
        guard baseline.entries.map(\.id) == current.entries.map(\.id) else { throw editConflict }
        for index in refreshed.entries.indices {
            let latest = current.entries[index]
            refreshed.entries[index].conversationID = latest.conversationID
            refreshed.entries[index].clearedConversationID = latest.clearedConversationID
            refreshed.entries[index].recoveredFromConversationID = latest.recoveredFromConversationID
            refreshed.entries[index].executionSettings = latest.executionSettings
        }
        refreshed.groups = baseline.groups.map { TerminalProfileGroup.selecting($0, entries: refreshed.entries) }
        refreshed.savedAt = current.savedAt
        refreshed.schema = current.schema
        guard refreshed == current else { throw editConflict }

        var result = draft
        for index in result.entries.indices {
            var edited = result.entries[index]
            guard let opened = openedEntries.first(where: { $0.id == edited.id }),
                  let slot = baseline.entries.firstIndex(where: { $0.id == opened.id })
                        ?? baseline.entries.firstIndex(where: { $0.key == opened.key })
                        ?? current.entries.firstIndex(where: { $0.key == opened.key }) else { continue }
            let original = baseline.entries[slot], latest = current.entries[slot]
            guard edited.agent == latest.agent, edited.providerHome == latest.providerHome else { continue }
            let followsOriginal = edited.conversationID == opened.conversationID && opened.conversationID == original.conversationID
            if followsOriginal || edited.conversationID == latest.conversationID {
                edited.conversationID = latest.conversationID
                edited.clearedConversationID = latest.clearedConversationID
                edited.recoveredFromConversationID = latest.recoveredFromConversationID
                var settings = edited.executionSettings ?? .init()
                for field in [\TerminalProfileExecutionSettings.model, \.reasoningEffort, \.serviceTier] {
                    if latest.executionSettings?[keyPath: field] != original.executionSettings?[keyPath: field],
                       settings[keyPath: field] == opened.executionSettings?[keyPath: field] {
                        settings[keyPath: field] = latest.executionSettings?[keyPath: field]
                    }
                }
                edited.executionSettings = settings.isEmpty ? nil : settings
                result.entries[index] = edited
            }
        }
        result.groups = result.groups.map { TerminalProfileGroup.selecting($0, entries: result.entries) }
        return result
    }
    func saveLocked(_ profile: TerminalSessionProfile) throws -> TerminalSessionProfile {
        let value=try profile.validated(),target=file(value.id)
        var info=stat()
        if lstat(target.path,&info)==0 {
            guard info.st_mode&S_IFMT == S_IFREG,info.st_uid == getuid() else {throw AppError.message("이 프로필 파일에 저장할 수 없습니다.")}
        } else {
            guard errno == ENOENT else {throw POSIXError(.EACCES)}
            guard try profileFiles().count < 200 else {throw AppError.message("프로필은 최대 200개까지 저장합니다.")}
        }
        try Self.write(try Self.encodeValidated(value),to:target);return value
    }
    @discardableResult public func importFile(_ source: URL) throws -> TerminalSessionProfile {
        var value=try Self.decode(Self.read(source));value.id=UUID();value.savedAt=Date();return try save(value)
    }
    public static func encode(_ value: TerminalSessionProfile) throws -> Data {
        try encodeValidated(value.validated())
    }
    private static func encodeValidated(_ value: TerminalSessionProfile) throws -> Data {
        let encoder=JSONEncoder();encoder.dateEncodingStrategy = .iso8601;encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        let data=try encoder.encode(value);guard data.count <= maximumBytes else {throw AppError.message("프로필 파일이 너무 큽니다.")};return data
    }
    public static func decode(_ data: Data) throws -> TerminalSessionProfile {
        guard data.count <= maximumBytes else {throw AppError.message("프로필 파일은 512KB 이하여야 합니다.")}
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        do {return try decoder.decode(TerminalSessionProfile.self,from:data).validated()}
        catch let error as AppError {throw error}
        catch {throw AppError.message("프로필 JSON 파일을 읽지 못했습니다. 파일 형식을 확인해주세요.")}
    }
    public static func read(_ url: URL) throws -> Data {
        let fd=open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd>=0 else {throw AppError.message("프로필 파일을 열지 못했습니다. 일반 JSON 파일을 선택해주세요.")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer {try? handle.close()}
        var info=stat();guard fstat(fd,&info)==0,info.st_mode&S_IFMT == S_IFREG,info.st_size>=0,info.st_size<=maximumBytes else {throw AppError.message("프로필 파일은 512KB 이하의 일반 JSON 파일이어야 합니다.")}
        let data=try handle.read(upToCount:maximumBytes+1) ?? Data();guard data.count<=maximumBytes else {throw AppError.message("프로필 파일이 너무 큽니다.")};return data
    }
    public static func write(_ data: Data,to url: URL) throws {
        let temporary=url.deletingLastPathComponent().appendingPathComponent(".profile-"+UUID().uuidString)
        let fd=open(temporary.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw AppError.message("프로필 파일을 저장할 수 없습니다. 폴더 접근 권한을 확인해주세요.")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? handle.close();try? FileManager.default.removeItem(at:temporary)}
        try handle.write(contentsOf:data)
        guard fsync(fd)==0,rename(temporary.path,url.path)==0 else {throw AppError.message("프로필 저장을 완료하지 못했습니다. 기존 파일은 유지됩니다.")}
    }
}

public struct TerminalProfileCandidate: Identifiable, Sendable {
    public var id: String
    public var entry: TerminalProfileEntry
    public var conversations: [CodexProfileConversation]
    public var detail: String?
    public var canQueryConversation: Bool
    public var pendingConversationLookup = false
    public var captureIssue: String?
    public var tty:String?
    public init(id: String,entry: TerminalProfileEntry,conversations: [CodexProfileConversation] = [],detail: String? = nil,tty:String?=nil, canQueryConversation: Bool = false) {
        self.canQueryConversation = canQueryConversation
        self.id=id;self.entry=entry;self.conversations=conversations;self.detail=detail;self.tty=tty
    }

    func requiringReview(_ reason:String) -> Self {
        var row = self
        row.entry.conversationID = ""
        row.entry.executionSettings = nil
        row.conversations = []
        row.detail = nil
        row.captureIssue = reason
        return row
    }
}
public struct CodexProfileConversation: Identifiable, Sendable {
    public var id: String
    public var title: String
    public init(id:String,title:String) {self.id=id;self.title=title}
}

public enum CodexProfileConversationBinding {
    public static func terminalName(_ title:String?,cwd:String)->String? {
        guard var title=title?.precomposedStringWithCanonicalMapping.trimmingCharacters(in:.whitespacesAndNewlines),
              !title.isEmpty,title.utf8.count<=16_384 else {return nil}
        if let first=title.unicodeScalars.first,(0x2800...0x28ff).contains(first.value),title.dropFirst().first==" " {
            title=String(title.dropFirst(2))
        }
        for attention in ["[ . ] Action Required | ","[ ! ] Action Required | "] where title.hasPrefix(attention) {
            title=String(title.dropFirst(attention.count));break
        }
        let suffix=" | "+URL(fileURLWithPath:cwd).lastPathComponent.precomposedStringWithCanonicalMapping
        guard title.hasSuffix(suffix) else {return nil}
        let name=String(title.dropLast(suffix.count))
        guard !name.isEmpty,!name.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else {return nil}
        return name
    }
    public static func match(title:String?,cwd:String,conversations:[CodexQueueConversation])->CodexQueueConversation? {
        guard let name=terminalName(title,cwd:cwd) else {return nil}
        let matches=conversations.filter {
            UUID(uuidString:$0.id) != nil && $0.name?.precomposedStringWithCanonicalMapping==name
        }
        return matches.count==1 ? matches[0]:nil
    }
}

public struct TerminalProfileRestoreResult: Identifiable, Sendable {
    public enum Phase: String, Sendable {case opened,alreadyOpen,needsReview,failed}
    public var id: UUID
    public var phase: Phase
    public var detail: String
    public var tty: String?
    public var missingConversationID: String?
    var restoredDirectory: String?
    public init(id:UUID,phase:Phase,detail:String,tty:String?=nil,missingConversationID:String?=nil) {
        self.id=id;self.phase=phase;self.detail=detail;self.tty=tty;self.missingConversationID=missingConversationID
    }
}

@MainActor public final class TerminalProfileRestorer {
    public private(set) var busy=false
    private struct Receipt {
        var tty:String?
        var failure:TerminalProfileLaunchFailure?
        var terminal:TerminalProcessIdentity?
    }
    private var dispatched:[String:Receipt]=[:]
    private struct RetryLocation {
        let layout: TerminalProfileTabLayout?
        let anchor: String?
        let terminal: TerminalProcessIdentity?
        let batch: CodexProfileLaunchBatch
    }
    private var retryLocations: [UUID: RetryLocation] = [:]
    private let terminalProcess: @Sendable () async -> TerminalProcessIdentity?
    public init(terminalProcess: @escaping @Sendable () async -> TerminalProcessIdentity? = {
        await Task.detached(priority:.userInitiated) { try? TerminalProcessLookup.running() }.value
    }) { self.terminalProcess = terminalProcess }

    public func restore(_ profile: TerminalSessionProfile,selected: Set<UUID>,active: [TerminalProfileEntry],
                        activeTerminalTTYs:[String:String]=[:],
                        directoryExists: (@Sendable (String)->Bool)? = nil,
                        terminalIsOpen: (@Sendable (String) async throws -> Bool)? = nil,
                        openTerminalTTYs: @Sendable () async throws -> Set<String> = {
                            try await Task.detached(priority:.userInitiated) { Set(try ProcessDiscovery.read().map { "/dev/" + $0.tty }) }.value
                        },
                        prepareTerminal: (@Sendable (TerminalProfileEntry,String?) async throws -> String)? = nil,
                        launch: @escaping @Sendable (TerminalProfileEntry,String?) async throws -> String,
                        placeWindow: (@Sendable (String, TerminalWindowBounds) async throws -> Void)? = nil,
                        selectTab:@Sendable (String,String) async throws -> Void = {_,_ in},
                        progress: @MainActor (TerminalProfileRestoreResult)->Void = {_ in}) async throws -> [TerminalProfileRestoreResult] {
        guard !busy else {throw AppError.message("이미 프로필을 복원하고 있습니다.")}
        let profile=try profile.validated();guard !selected.isEmpty,selected.isSubset(of:Set(profile.entries.map(\.id))) else {throw AppError.message("복원할 세션을 선택해주세요.")}
        busy=true;defer {busy=false};var results:[TerminalProfileRestoreResult]=[]
        func group(_ entry:TerminalProfileEntry)->String? {entry.host == .terminal ? entry.terminalTab?.window.uuidString ?? "legacy":nil}
        let entries=profile.entries.enumerated().sorted {a,b in
            let left=(a.element.host == .terminal ? 0:1,a.element.terminalTab?.windowOrder ?? 512,a.element.terminalTab?.tabOrder ?? a.offset)
            let right=(b.element.host == .terminal ? 0:1,b.element.terminalTab?.windowOrder ?? 512,b.element.terminalTab?.tabOrder ?? b.offset)
            return left==right ? a.offset<b.offset:left<right
        }.map(\.element)
        var terminal = entries.contains(where: { $0.host == .terminal }) ? await terminalProcess() : nil
        let activeKeys=Set(active.map(\.key))
        let activeByTTY = Dictionary(grouping:active.filter { $0.host == .terminal && $0.resumesConversation && activeTerminalTTYs[$0.key] != nil },
                                     by:{ activeTerminalTTYs[$0.key]! })
        var anchors:[String:String]=[:],knownTTYs:[String:String]=[:],openedGroups=Set<String>()
        var unresolvedGroups=Set<String>(),unconfirmedTabs=Set<String>()
        var checkedTTYs: Set<String>?
        var readTTYs = false
        func isOpen(_ tty: String) async -> Bool? {
            if let terminalIsOpen { return try? await terminalIsOpen(tty) }
            if !readTTYs { checkedTTYs = try? await openTerminalTTYs(); readTTYs = true }
            return checkedTTYs?.contains(tty)
        }
        for entry in entries {
            if let tty=activeTerminalTTYs[entry.key],activeKeys.contains(entry.key),TerminalProfileLauncher.validTTY(tty) {
                knownTTYs[entry.key]=tty
                if dispatched[entry.key]?.failure != nil {
                    dispatched[entry.key] = Receipt(tty:tty,terminal:terminal)
                    retryLocations.removeValue(forKey:entry.id)
                }
                if let key=group(entry),anchors[key]==nil {anchors[key]=tty}
                continue
            }
            if activeKeys.contains(entry.key),let key=group(entry) {unresolvedGroups.insert(key)}
            if let receipt=dispatched[entry.key] {
                if receipt.failure?.tab == .unconfirmedWindow, let owner = receipt.terminal,
                   let terminal, terminal != owner {
                    dispatched.removeValue(forKey: entry.key)
                    retryLocations.removeValue(forKey: entry.id)
                    continue
                }
                if let tty=receipt.tty {
                    if entry.host == .terminal {
                        let restarted = receipt.terminal.map { old in terminal.map { $0 != old } ?? false } ?? false
                        let reused = entry.resumesConversation && activeByTTY[tty]?.contains(where: { $0.key != entry.key }) == true
                        if restarted || reused {dispatched.removeValue(forKey:entry.key);continue}
                    }
                    let open = await isOpen(tty)
                    if open==false {dispatched.removeValue(forKey:entry.key)}
                    else if open==true {
                        knownTTYs[entry.key]=tty
                        if let key=group(entry),anchors[key]==nil {anchors[key]=tty}
                    } else if open==nil,let key=group(entry) {unresolvedGroups.insert(key)}
                } else if let key=group(entry) {unresolvedGroups.insert(key)}
                if dispatched[entry.key]?.failure?.command == .uncertain, let key=group(entry) { unconfirmedTabs.insert(key) }
            }
        }
        let existingGroups = Set(anchors.keys).union(unresolvedGroups)
        func finishGroup(_ key:String) async {
            guard openedGroups.contains(key),!existingGroups.contains(key),!Task.isCancelled,let lastOpened=anchors[key] else {return}
            let candidates=entries.filter {selected.contains($0.id) && group($0)==key && knownTTYs[$0.key] != nil}
            guard let target=candidates.first(where:{$0.terminalTab?.selected == true}) ?? candidates.first,
                  let tty=knownTTYs[target.key],tty != lastOpened else {return}
            do {try await selectTab(tty,lastOpened)}
            catch {
                if let index=results.firstIndex(where: {result in result.phase == .opened && entries.contains(where:{$0.id==result.id && group($0)==key})}) {
                    results[index].detail += " 선택 탭 복원은 확인하지 못했습니다: "+error.localizedDescription;progress(results[index])
                }
            }
        }
        let check: TerminalProfileDirectories.Check = directoryExists ?? { TerminalProfileDirectories.accessible($0) }
        let pending = entries.filter { selected.contains($0.id) && !activeKeys.contains($0.key) && dispatched[$0.key] == nil }
        let directories = await TerminalProfileDirectories.resolve(pending, check: check)
        let pendingIDs = Set(pending.map(\.id))
        let unavailable = pendingIDs.subtracting(directories.keys)
        let planned = entries.map { entry in
            var copy = entry
            if let path = directories[entry.id] { copy.cwd = path }
            return copy
        }
        func conflicts(_ entry: TerminalProfileEntry) -> Bool {
            entry.resumesConversation && active.contains {
                $0.agent == entry.agent && $0.cwd == entry.cwd && $0.providerHome == entry.providerHome && UUID(uuidString:$0.conversationID) == nil
            }
        }
        let selectedEntries = planned.filter { selected.contains($0.id) }
        // Omitted entries must not require a tab bar, anchor a window or take
        // a slot from a healthy sibling. Keep the original tab ordinals.
        let batch = CodexProfileLaunchBatch(entries: planned.filter { !unavailable.contains($0.id) },
                                           pendingEntries: selectedEntries.filter { directories[$0.id] != nil && !conflicts($0) })
        struct Job {
            let entry: TerminalProfileEntry
            let anchor: String?
            let locations: CodexProfileLaunchBatch
            let tty: String?
        }
        var jobs: [Job] = []
        var placementNotes: [UUID: String] = [:]
        func place(_ entry: TerminalProfileEntry, tty: String, anchor: String?, locations: CodexProfileLaunchBatch) async -> String {
            var placementDetail = ""
            if !Task.isCancelled, anchor == nil, entry.host == .terminal, let bounds = entry.terminalTab?.bounds {
                do {
                    if let placeWindow { try await placeWindow(tty, bounds) }
                    else if let target = locations.openedTabs.withLock({ $0[entry.id] }), target.tty == tty, let owner = target.owner {
                        try await TerminalProfileLauncher.placeWindow(tty: tty, windowID: target.windowID, owner: owner, bounds: bounds)
                    } else { throw AppError.message("실행을 확인한 원래 창을 찾지 못했습니다.") }
                }
                catch { placementDetail = " 창 위치 복원 실패 · " + error.localizedDescription }
            }
            return placementDetail
        }
        func completed(_ entry: TerminalProfileEntry, tty: String, anchor: String?, locations: CodexProfileLaunchBatch) async -> TerminalProfileRestoreResult {
            let key = group(entry)
            retryLocations.removeValue(forKey: entry.id)
            if entry.host == .terminal, terminal == nil {terminal = await terminalProcess()}
            dispatched[entry.key]=Receipt(tty:tty,terminal:entry.host == .terminal ? terminal:nil)
            knownTTYs[entry.key]=tty
            if let key {
                if prepareTerminal == nil { anchors[key] = tty }
                openedGroups.insert(key)
            }
            let moved = entries.first { $0.id == entry.id }?.cwd != entry.cwd
            let detail = moved ? "같은 대화 ID로 확인한 폴더에서 \(entry.agent)를 실행했습니다. \(entry.cwd)" : "원래 탭에서 \(entry.agent) 실행을 확인했습니다."
            let placementDetail: String
            if let staged = placementNotes[entry.id] { placementDetail = staged }
            else { placementDetail = await place(entry, tty: tty, anchor: anchor, locations: locations) }
            var result = TerminalProfileRestoreResult(id:entry.id,phase:.opened,detail:detail+placementDetail,tty:tty)
            if moved { result.restoredDirectory = entry.cwd }
            return result
        }
        func failed(_ entry: TerminalProfileEntry, error: Error, afterPreparation: Bool = false) async -> TerminalProfileRestoreResult {
            let key = group(entry)
            let failure = TerminalProfileLaunchFailure(error)
            let tty: String?
            if case .located(let located) = failure.tab {
                tty = located
                if let key, !afterPreparation { anchors[key] = located }
            } else { tty = nil }
            if failure.command == .notSent && failure.tab != .unconfirmedWindow {
                dispatched.removeValue(forKey: entry.key)
            } else {
                if failure.tab == .unconfirmedWindow, terminal == nil { terminal = await terminalProcess() }
                dispatched[entry.key] = Receipt(tty: tty, failure: failure, terminal: terminal)
                if let key, tty == nil { unresolvedGroups.insert(key) }
            }
            if let key, failure.command == .uncertain || failure.tab == .unknown || failure.tab == .unconfirmedWindow {
                unconfirmedTabs.insert(key)
            }
            let detail: String
            switch (failure.command, failure.tab) {
            case (.notSent, .unconfirmedWindow):
                detail = failure.message + " 새 창의 위치가 확인될 때까지 다시 열지 않습니다. 대화 명령은 전송하지 않았습니다."
            case (.notSent, .unknown):
                detail = failure.message + " 탭 생성 결과를 확인한 뒤 다시 시도해주세요. 대화 명령은 전송하지 않았습니다."
            case (.uncertain, _):
                detail = "복원 명령의 전달 결과를 확인하지 못했습니다. " + failure.message
            default:
                detail = failure.message
            }
            return .init(id:entry.id,phase:failure.command == .notSent && failure.tab != .unconfirmedWindow ? .failed:.needsReview,
                           detail:detail,tty:tty,missingConversationID:failure.missingConversationID)
        }
        for (position,entry) in selectedEntries.enumerated() {
            let key=group(entry)
            let result:TerminalProfileRestoreResult
            if !activeKeys.contains(entry.key),let receipt=dispatched[entry.key],receipt.tty == nil || receipt.failure != nil {
                result = .init(id:entry.id,phase:.needsReview,detail:"이전 복원 결과를 확인하지 못했습니다. 같은 항목을 다시 열기 전에 터미널을 확인해주세요."+(receipt.failure.map {" 원인: "+$0.message} ?? ""))
            } else if activeKeys.contains(entry.key) || dispatched[entry.key] != nil {
                result = .init(id:entry.id,phase:.alreadyOpen,detail:"이미 실행 중인 세션입니다.",tty:knownTTYs[entry.key])
            } else if conflicts(entry) {
                result = .init(id:entry.id,phase:.needsReview,detail:"같은 폴더의 CLI가 실행 중입니다. 원래 대화를 확인한 뒤 복원해주세요.")
            } else if Task.isCancelled {
                result = .init(id:entry.id,phase:.needsReview,detail:"복원이 중단되었습니다. 이 항목은 실행하지 않았습니다.")
            } else if unavailable.contains(entry.id) {
                let external = entry.cwd.hasPrefix("/Volumes/")
                result = .init(id:entry.id,phase:external ? .needsReview : .failed,
                               detail:external ? "외장 볼륨의 작업 폴더를 열 수 없습니다. 드라이브를 연결한 뒤 이 항목을 다시 복원해주세요." :
                                "작업 폴더를 열 수 없습니다. 프로필에서 폴더 경로를 확인한 뒤 이 항목을 다시 복원해주세요.")
            } else if let key,unconfirmedTabs.contains(key) || (anchors[key]==nil && unresolvedGroups.contains(key)) {
                result = .init(id:entry.id,phase:.needsReview,detail:"같은 창의 이전 복원 위치를 확인하지 못해 이 탭은 열지 않았습니다. 원래 Terminal 창을 확인해주세요.")
            } else {
                dispatched[entry.key]=Receipt(tty:nil)
                do {
                    let previous = retryLocations[entry.id]
                    var retry = previous?.layout == entry.terminalTab && previous?.terminal == terminal ? previous : nil
                    if let remembered = retry?.anchor, await isOpen(remembered) == false {
                        retry = nil
                        retryLocations.removeValue(forKey: entry.id)
                    }
                    let anchor = key.flatMap { anchors[$0] } ?? retry?.anchor
                    let locations = retry?.batch ?? batch
                    retryLocations[entry.id] = .init(layout: entry.terminalTab, anchor: anchor, terminal: terminal, batch: locations)
                    if let prepareTerminal {
                        let tty: String?
                        if entry.host == .terminal {
                            tty = try await CodexProfileLaunchBatch.$current.withValue(locations) { try await prepareTerminal(entry,anchor) }
                            if let tty {
                                guard !jobs.contains(where: { $0.tty == tty }) else {
                                    throw TerminalProfileLaunchFailure(.notSent, .unchanged, "두 프로필 항목이 같은 탭을 가리킵니다.")
                                }
                                if let key { anchors[key] = tty }
                                placementNotes[entry.id] = await place(entry, tty: tty, anchor: anchor, locations: locations)
                            }
                            if terminal == nil { terminal = await terminalProcess() }
                            retryLocations[entry.id] = .init(layout: entry.terminalTab, anchor: anchor, terminal: terminal, batch: locations)
                        } else { tty = nil }
                        jobs.append(Job(entry: entry, anchor: anchor, locations: locations, tty: tty))
                        continue
                    }
                    let tty=try await CodexProfileLaunchBatch.$current.withValue(locations) { try await launch(entry,anchor) }
                    result = await completed(entry, tty: tty, anchor: anchor, locations: locations)
                } catch {
                    result = await failed(entry, error: error)

                }
            }
            results.append(result);progress(result)
            if prepareTerminal == nil, let key,position+1==selectedEntries.count || group(selectedEntries[position+1]) != key {
                await finishGroup(key)
            }
        }
        if prepareTerminal != nil {
            // Volumes can disappear while other windows are being prepared.
            // Recheck the exact planned path before any CLI or recovery command.
            let reachable = await TerminalProfileDirectories.resolve(jobs.map(\.entry), check: check, allowMoved: false)
            var next = jobs.makeIterator()
            await withTaskGroup(of: (Job, Result<String, Error>).self) { tasks in
                func submit(_ job: Job) {
                    tasks.addTask {
                        do {
                            guard !Task.isCancelled else {
                                throw TerminalProfileLaunchFailure(.notSent, job.tty.map(TerminalProfileLaunchFailure.Tab.located) ?? .unchanged, "복원이 중단되었습니다.")
                            }
                            guard reachable[job.entry.id] == job.entry.cwd else {
                                throw TerminalProfileLaunchFailure(.notSent, job.tty.map(TerminalProfileLaunchFailure.Tab.located) ?? .unchanged,
                                                                   "복원 중에 작업 폴더 연결이 끊겼습니다. 폴더를 확인하고 이 항목을 다시 복원해주세요.")
                            }
                            let tty = try await CodexProfileLaunchBatch.$current.withValue(job.locations) { try await launch(job.entry, job.anchor) }
                            return (job, .success(tty))
                        } catch { return (job, .failure(error)) }
                    }
                }
                for _ in 0..<3 { if let job = next.next() { submit(job) } }
                while let (job, outcome) = await tasks.next() {
                    let result: TerminalProfileRestoreResult
                    switch outcome {
                    case .success(let tty):
                        result = await completed(job.entry, tty: tty, anchor: job.anchor, locations: job.locations)
                    case .failure(let error):
                        result = await failed(job.entry, error: error, afterPreparation: true)
                    }
                    results.append(result)
                    progress(result)
                    if let job = next.next() { submit(job) }
                }
            }
            for key in openedGroups.sorted() { await finishGroup(key) }
            let order = Dictionary(uniqueKeysWithValues: selectedEntries.enumerated().map { ($0.element.id, $0.offset) })
            results.sort { order[$0.id]! < order[$1.id]! }
        }
        return results
    }
}

public enum TerminalProfileLauncher {
    public static func validTTY(_ tty:String)->Bool {tty.range(of:#"^/dev/ttys[0-9]+$"#,options:.regularExpression) != nil}
    public static func script(_ entry: TerminalProfileEntry,targetTTY:String?=nil,nativeRuntimeRoot:String?=nil) throws -> String {
        try script(entry,targetTTY:targetTTY,command:entry.resumeCommand(nativeRuntimeRoot:nativeRuntimeRoot))
    }
    package static func script(_ entry:TerminalProfileEntry,targetTTY:String?,command rawCommand:String,commandFile:TerminalProfileCommandFile? = nil,
                       existingWindowID: UInt32? = nil) throws ->String {
        let command=try AutomationScript.literal(rawCommand)
        if entry.host == .iterm {
            return """
            (()=>{
              const app=Application('com.googlecode.iterm2');
              const window=app.createWindowWithDefaultProfile({command:\(command)});
              return JSON.stringify({tty:window.currentSession().tty()});
            })();
            """

        }
        let target=try AutomationScript.literal(targetTTY as Any? ?? NSNull()),settings=try AutomationScript.literal(entry.terminalTab?.settingsName as Any? ?? NSNull()),title=try AutomationScript.literal(entry.terminalTab?.customTitle as Any? ?? NSNull())
        if let commandFile {
            guard let targetTTY, validTTY(targetTTY), let existingWindowID else {
                throw AppError.message("명령을 전달할 Terminal 탭을 확인하지 못했습니다.")
            }
            let path = try AutomationScript.literal(HookInstaller.quote(commandFile.url.path))
            return """
            (()=>{
              const app=Application('com.apple.Terminal'),target=\(target),settings=\(settings),title=\(title);
              \(AutomationScript.terminalTypingGuard)
              \(TerminalProfileScriptQueries.inventory)
              let commandAttempted=false;
              try {
                const {tab}=exactTab({tty:target,windowID:\(existingWindowID)});
                const jobs=tab.processes().map(p=>String(p).trim().split(/\\s+/)[0].split('/').pop().replace(/^-/,'')).filter(p=>p!=='login');
                if(jobs.length!==1 || !/^(zsh|bash|sh|fish|tcsh|csh|dash|ksh)$/.test(jobs[0]) || tab.busy())
                  return JSON.stringify({waiting:true});
                const line=String(tab.contents()).trimEnd().split(/\\r?\\n/).pop().trim();
                const prompt=/(?:^|\\s|[~/:\\w-])[%$#❯➜](?:\\s|$)/.exec(line);
                if(!prompt)return JSON.stringify({waiting:true});
                if(line.slice(prompt.index+prompt[0].length).trim()!=='')throw Error('대상 탭에 입력 중인 내용이 있습니다.');
                const profile=settings===null ? null:app.settingsSets.byName(settings);
                if(profile!==null&&!profile.exists())throw Error('저장한 Terminal 설정 프로필이 없습니다.');
                if(inputHeld(target))return JSON.stringify({waiting:true,commandAttempted:false,error:'대상 탭의 키보드 입력이 끝나기를 기다립니다.'});
                if(profile!==null && tab.currentSettings().name()!==settings)tab.currentSettings=profile;
                if(title!==null && tab.customTitle()!==title)tab.customTitle=title;
                if(tab.tty()!==target || tab.busy() || String(tab.contents()).trimEnd().split(/\\r?\\n/).pop().trim()!==line)
                  throw Error('명령 전달 전에 대상 탭이 바뀌었습니다.');
                commandAttempted=true;
                app.doScript((['fish','tcsh','csh'].includes(jobs[0])?'/bin/sh ':'. ')+\(path),{in:tab});
                return JSON.stringify({tty:target});
              }catch(error){return JSON.stringify({error:String(error.message||error),commandAttempted});}
            })();
            """
        }
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),target=\(target),settings=\(settings),title=\(title);
          \(AutomationScript.terminalTypingGuard)
          let stage='Terminal 연결 준비',commandAttempted=false;
          try {
          const profile=settings===null ? null:app.settingsSets.byName(settings);
          if(profile!==null && !profile.exists())throw Error('저장한 Terminal 설정 프로필이 없습니다: '+settings);
          \(TerminalProfileScriptQueries.matchingTab)
          let tab;
          if(target!==null){
            stage='복원 대상 탭 연결 확인';tab=matchingTab(target);
            const processes=tab.processes();
            if(tab.busy() || !processes.length || !processes.every(p=>/^(?:-?(?:zsh|bash|sh|fish|tcsh|csh|dash|ksh)|login)$/.test(String(p).trim().split(/\\s+/)[0].split('/').pop())))throw Error('새 탭에서 다른 작업이 실행 중이어서 대화 명령을 보내지 않았습니다.');
            if(profile!==null)tab.currentSettings=profile;
            if(title!==null)tab.customTitle=title;
            if(inputHeld(target))throw Error('대상 탭에서 입력 중입니다.');
            stage='대화 명령 전달';commandAttempted=true;
            app.doScript(\(command),{in:tab});
          }else{
            stage='새 창에 대화 명령 전달';commandAttempted=true;
            tab=app.doScript(\(command));
            if(profile!==null)tab.currentSettings=profile;
            if(title!==null)tab.customTitle=title;
          }
          stage='복원된 터미널 확인';return JSON.stringify({tty:tab.tty()});
          }catch(error){return JSON.stringify({error:stage+': '+String(error.message||error),commandAttempted});}
        })();
        """
    }
    package static func placementScript(tty: String, windowID: UInt32, frame: CGRect) throws -> String {
        let row = try AutomationScript.literal(["tty": tty, "windowID": windowID] as JSONObject)
        let placement = try AutomationScript.literal(["x":frame.minX, "y":frame.minY, "width":frame.width, "height":frame.height])
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),row=\(row);
          if(!app.running())throw Error('Terminal 창이 닫혔습니다.');
          \(TerminalProfileScriptQueries.inventory)
          const {window}=exactTab(row);
          if(window.selectedTab().tty()!==row.tty)throw Error('복원한 Terminal 창의 선택이 바뀌었습니다.');
          window.bounds=\(placement);
          return 'placed';
        })();
        """
    }

    static func placeWindow(tty: String, windowID: UInt32, owner: TerminalProcessIdentity, bounds: TerminalWindowBounds) async throws {
        guard validTTY(tty), windowID > 0 else { throw AppError.message("창 위치를 적용할 탭을 확인하지 못했습니다.") }
        let work = Task.detached(priority: .userInitiated) {
            guard let frame = TerminalProfileWindowPlacement.fit(bounds, displays: TerminalProfileWindowPlacement.displays()) else {
                throw AppError.message("창을 배치할 화면을 확인하지 못했습니다.")
            }
            let script = try placementScript(tty: tty, windowID: windowID, frame: frame)
            _ = try AutomationIPC.shared.run(host:"Terminal", readOnly:false, budget:5, admissionWait:3) {
                try Task.checkCancellation()
                guard TerminalProcessLookup.identity(pid: owner.pid) == owner else { throw TerminalProfileAccessError.terminalNotRunning }
                return try AutomationScript.run(script, app:"Terminal", denied:.permissionDenied, timeout:5)
            }
        }
        try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
    }

    public static func selectTab(_ tty:String, afterOpening lastTTY:String) async throws {
        guard validTTY(tty),validTTY(lastTTY),tty != lastTTY else {return}
        try await Task.detached(priority:.utility) {
            try AutomationIPC.shared.run(host:"Terminal",readOnly:false,budget:6,admissionWait:3) {
                guard let owner = try? TerminalProcessLookup.running(),
                      let last = try TerminalAppleEvents.profileWindowMetadata(tty:lastTTY,owner:owner),
                      !last.minimized,last.selected else {return}
                let reader = try TerminalNativeTabReader.terminal(owner:owner)
                let rows = try TerminalProfileTopology.readRows([tty,lastTTY],timeout:3)
                guard let target = rows.first(where:{$0.tty == tty}),let previous = rows.first(where:{$0.tty == lastTTY}),
                      previous.windowID == last.windowID,previous.selected else {return}
                if previous.windowID == target.windowID {
                    let script = try selectionScript(tty,afterOpening:lastTTY)
                    _ = try AutomationScript.run(script,app:"Terminal",denied:.permissionDenied,timeout:3)
                } else {
                    try reader.selectRestoredTab(row:target,afterOpening:last.windowID)
                }
            }
        }.value
    }
    public static func selectionScript(_ tty:String,afterOpening lastTTY:String? = nil) throws -> String {
        guard validTTY(tty) else {throw AppError.message("선택할 Terminal 탭을 확인하지 못했습니다.")}
        let target=try AutomationScript.literal(tty)
        let selection:String
        if let lastTTY {
            guard validTTY(lastTTY) else {throw AppError.message("복원한 탭을 확인하지 못했습니다.")}
            let previous=try AutomationScript.literal(lastTTY)
            selection="""
              if(window.miniaturized() || window.selectedTab().tty()!==\(previous) || app.frontmost())return 'user selection preserved';
              window.selectedTab=tab;
            """
        } else {selection="window.miniaturized=false;window.selectedTab=tab;window.index=1;app.activate();"}
        return """
        (()=>{
          const app=Application('com.apple.Terminal');
          \(TerminalProfileScriptQueries.inventory)
          const row=uniqueRow(inventory(),\(target));
          if(!row)throw Error('선택할 탭이 닫혔거나 바뀌었습니다.');
          const {window,tab}=exactTab(row);
          \(selection)
          return 'selected';
        })();
        """
    }
}
