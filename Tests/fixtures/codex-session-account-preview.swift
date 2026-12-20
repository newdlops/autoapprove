import AppKit
import SwiftUI
import AutoApproveCore

@MainActor private struct AccountPanelPreview:View {
    @State private var shared=true
    @State private var detach=false
    @State private var move=false
    let engine:ApprovalEngine
    @State private var action="아직 실행하지 않음"
    static func info(shared:Bool,long:Bool=false,existing:Bool=false) -> CodexSessionAccount {
        .init(sessionID:"owned-fixture",target:.init(home:"/fixture/account",executable:"/fixture/codex"),
            identity:.init(provider:"ChatGPT",email:long ? String(repeating:"long-account-",count:16)+"@example.test":"session@example.test",plan:"pro"),sharedSessions:shared ? 5:1,
            loginGroupName:existing ? nil:long ? String(repeating:"긴 로그인 그룹 ",count:7):(shared ? "개발 공통":"개인 작업"),serverPID:shared ? 42421:42422)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Toggle("공통 서버 합성 상태",isOn:$shared)
            CodexSessionAccountContent(account:Self.info(shared:shared),loading:false,error:nil,disabled:false,
                refresh:{action="계정 새로 확인"},login:{action=shared ? "공유 로그인 범위: 5개 세션":"개별 로그인 범위: 1개 세션"},reconnect:{action="현재 로그인 재연결 요청"},changeGroup:{move=true},makeIndependent:{detach=true},verifyServerLink:{action="전체 연결 확인 요청"})
            Divider();Text(action).accessibilityIdentifier("fixture-action");Spacer()
        }.padding(24).frame(width:500,height:400)
        .sheet(isPresented:$detach){CodexSessionDetachView(engine:engine,source:Self.info(shared:shared),close:{detach=false})}
        .sheet(isPresented:$move){CodexSessionMoveView(engine:engine,source:Self.info(shared:shared),close:{move=false})}
    }
}
/// Drive SwiftUI's real disclosure binding without taking keyboard or mouse focus.
@MainActor private final class DisclosureFixture: ObservableObject {
    @Published var expanded = false
    @Published var visible = true
    var reads = 0
    var cancelled = 0
    var activations = 0

    func read() async throws -> [CodexAccountTransitionTarget] {
        reads += 1
        do { try await Task.sleep(for: .seconds(10)) }
        catch { cancelled += 1; throw error }
        return []
    }
}
private struct DrivenDisclosure: DisclosureGroupStyle {
    @ObservedObject var fixture: DisclosureFixture
    func makeBody(configuration: Configuration) -> some View {
        VStack {
            configuration.label
            // Include the content even when collapsed, as some native styles do.
            configuration.content
        }
        .onChange(of: fixture.expanded) { _, value in configuration.isExpanded = value }
    }
}
@MainActor private struct DisclosureHarness: View {
    @ObservedObject var fixture: DisclosureFixture
    let engine: ApprovalEngine
    var body: some View {
        CodexSessionAccountView(engine: engine, sessionID: "fixture-account")
            .disclosureGroupStyle(DrivenDisclosure(fixture: fixture))
            .environment(\.automationWindowVisible, fixture.visible)
            .refreshOnWindowActivation(visible: fixture.visible) { fixture.activations += 1 }
    }
}

@MainActor private func verifyDisclosure(at output: URL) throws {
    let fixture = DisclosureFixture()
    let engine = try ApprovalEngine(paths: .init(directory: output.appendingPathComponent("disclosure-fixture")),
        processReader: { [] }, nativeKeyboardActivity: .inactive, codexAccountTargets: { _ in try await fixture.read() })
    defer { engine.stop() }
    engine.updateDiscovery([AgentSession(id: "fixture-account", agent: .codex, pid: 1234567, started: "fixture",
        tty: "/dev/fixture", cwd: "/fixture", terminal: .terminal)], records: [])
    let view = NSHostingView(rootView: DisclosureHarness(fixture: fixture, engine: engine))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    func pump(until condition: () -> Bool = { false }, seconds: TimeInterval = 0.2) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } while !condition() && Date() < end
    }
    pump()
    guard fixture.reads == 0 else { throw AppError.message("Collapsed account started polling") }
    fixture.expanded = true
    pump(until: { fixture.reads > 0 }, seconds: 2)
    guard fixture.reads == 1 else { throw AppError.message("Expansion did not start exactly one account query") }
    fixture.expanded = false
    pump(until: { fixture.cancelled > 0 }, seconds: 2)
    guard fixture.cancelled == 1 else { throw AppError.message("Collapse did not cancel the account query") }
    fixture.visible = false
    fixture.expanded = true
    pump()
    let hiddenCount = fixture.activations
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    pump()
    guard fixture.activations == hiddenCount else { throw AppError.message("Hidden window refreshed on activation") }
    guard fixture.reads == 1 else { throw AppError.message("Hidden account started polling") }
    fixture.visible = true
    pump(until: { fixture.reads > 1 }, seconds: 2)
    guard fixture.reads == 2 else { throw AppError.message("Visible expanded account did not resume polling") }
    let visibleCount = fixture.activations
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    pump()
    guard fixture.activations == visibleCount + 1 else { throw AppError.message("Visible window missed activation refresh") }
    print("PASS visible settings activation refresh")
    print("PASS native account disclosure: collapsed, expanded, cancelled, hidden and visible again")
}

@main struct SessionAccountPreviewApp {
    @MainActor static func main() throws {
        _=NSApplication.shared;NSApp.setActivationPolicy(.regular)
        let output=URL(fileURLWithPath:CommandLine.arguments[1]);try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        try verifyDisclosure(at: output)
        let engine=try ApprovalEngine(paths:.init(directory:output.appendingPathComponent("private-fixture")),processReader:{[]},nativeKeyboardActivity:.inactive)
        defer{engine.stop()}
        for mode in ["shared","individual","existing","long","loading","error","busy","standalone"] {for dark in [false,true] {for width in [350.0,600.0] {
            let info=["loading","error","standalone"].contains(mode) ? nil:AccountPanelPreview.info(shared:mode != "individual",long:mode=="long",existing:mode=="existing")
            let standalone=mode=="standalone" ? CodexStandaloneSession(session:.init(id:"owned-standalone",agent:.codex,pid:42423,started:"owned",tty:"/dev/ttys999",cwd:"/fixture/workspace",terminal:.terminal),home:"/fixture/standalone",executable:"/fixture/codex"):nil
            let root=CodexSessionAccountContent(account:info,loading:mode=="loading",error:mode=="error" ? "연결 서버를 확인하지 못했습니다. 현재 세션을 유지하고 계정을 다시 확인해주세요.":nil,disabled:mode=="busy",refresh:{},login:{},reconnect:{},changeGroup:{},standalone:standalone,makeIndependent:{},verifyServerLink:{},observedAt:Date(timeIntervalSince1970:1793721600),reconnecting:mode=="busy")
                .padding(16).frame(width:width,alignment:.topLeading).frame(minHeight:420,alignment:.topLeading).background(Color(nsColor:.windowBackgroundColor)).environment(\.colorScheme,dark ? .dark:.light)
            let view=NSHostingView(rootView:root);view.frame=NSRect(x:0,y:0,width:width,height:max(420,view.fittingSize.height));view.appearance=NSAppearance(named:dark ? .darkAqua:.aqua)
            let window=NSWindow(contentRect:view.frame,styleMask:[.borderless],backing:.buffered,defer:false);window.contentView=view
            view.layoutSubtreeIfNeeded();view.displayIfNeeded();RunLoop.main.run(until:Date().addingTimeInterval(0.05))
            let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds)!;view.cacheDisplay(in:view.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("\(mode)-\(dark ? "dark":"light")-\(Int(width)).png"))
        }}}
        let detach=NSHostingView(rootView:CodexSessionDetachView(engine:engine,source:AccountPanelPreview.info(shared:true),close:{}).background(Color(nsColor:.windowBackgroundColor)).environment(\.colorScheme,.light))
        detach.frame=NSRect(x:0,y:0,width:600,height:CodexFeatureSupport.canMoveOpenSessions ? 660:240)
        let panel=NSWindow(contentRect:detach.frame,styleMask:[.borderless],backing:.buffered,defer:false);panel.contentView=detach
        detach.appearance=NSAppearance(named:.aqua);detach.layoutSubtreeIfNeeded();detach.displayIfNeeded();RunLoop.main.run(until:Date().addingTimeInterval(0.1))
        let image=detach.bitmapImageRepForCachingDisplay(in:detach.bounds)!;detach.cacheDisplay(in:detach.bounds,to:image)
        try image.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("detach.png"))
        for dark in [false,true] {
            let root=VStack(alignment:.leading,spacing:20) {
                Text("대화 이동·복원 상태").font(.title2.weight(.semibold))
                CodexMoveScopeSummary(conversationCount:37,restartingSessionCount:12)
                CodexMoveScopeSummary(conversationCount:1,restartingSessionCount:1)
                Divider()
                CodexMoveProgressNotice(detail:"원래 터미널에서 같은 Session ID로 다시 연결되는지 확인 중입니다. 터미널 12개 중 11개의 연결을 확인했습니다.",complete:false)
                Label("원래 터미널의 연결이 바뀌었습니다. 새 실행을 반복하지 않고 저장된 단계에서 복원 결과를 다시 확인합니다.",systemImage:"exclamationmark.circle")
                    .foregroundStyle(.red).font(.caption).fixedSize(horizontal:false,vertical:true)
                CodexMoveProgressNotice(detail:"선택한 터미널의 이동과 관련 터미널·그룹 재연결을 확인했습니다.",complete:true)
                Text(String(repeating:"/긴 로그인 그룹과 작업 폴더",count:10)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }.padding(24).frame(width:600,alignment:.leading).background(Color(nsColor:.windowBackgroundColor)).environment(\.colorScheme,dark ? .dark:.light)
            let view=NSHostingView(rootView:root);view.frame=NSRect(x:0,y:0,width:600,height:view.fittingSize.height)
            view.appearance=NSAppearance(named:dark ? .darkAqua:.aqua)
            let window=NSWindow(contentRect:view.frame,styleMask:[.borderless],backing:.buffered,defer:false);window.contentView=view
            view.layoutSubtreeIfNeeded();view.displayIfNeeded()
            let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds)!;view.cacheDisplay(in:view.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("move-states-\(dark ? "dark":"light").png"))
        }
        print("Rendered 32 native account panel states; synthetic identities only")
        if CommandLine.arguments.contains("--interactive") {
            let window=NSWindow(contentRect:NSRect(x:100,y:100,width:500,height:400),styleMask:[.titled,.closable],backing:.buffered,defer:false)
            window.title="AutoApprove 세션 계정 합성 검사";window.contentView=NSHostingView(rootView:AccountPanelPreview(engine:engine));window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true);NSApp.run()
        }
    }
}
