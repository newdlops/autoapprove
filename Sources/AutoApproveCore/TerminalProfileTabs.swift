import Foundation
import CoreGraphics
import os
import AppKit

enum TerminalProfileScriptQueries {
    static let windowIDs = """
    function realWindowIDs(ids){
      if(!Array.isArray(ids)||ids.length>512||ids.some(id=>id!==null&&(!Number.isInteger(id)||id<=0)))
        throw Error('Terminal 창·탭 구성을 확인하지 못했습니다.');
      const real=ids.filter(id=>id!==null);
      if(new Set(real).size!==real.length)throw Error('Terminal 창을 구분하지 못했습니다.');
      return real;
    }
    """
    // Window order is only used to correlate two bulk reads. Every returned
    // tab is resolved inside a window addressed by its immutable Apple Event ID.
    static let addressedTabs = windowIDs + """

    function tabAddresses(tty){
      const rows=(ids,groups)=>groups.flatMap((tabs,i)=>ids[i]===null?[]:(tabs||[]).map(tty=>({tty,windowID:ids[i]})));
      for(let attempt=0;attempt<2;attempt++){
        const ids=app.windows.id(),real=realWindowIDs(ids);
        let groups;
        try{groups=app.windows.tabs.tty();}catch(error){
          if(![-1700,-1708].includes(Number(error.errorNumber||error.number)))throw error;
          if(tty===undefined)break;
          groups=app.windows.tabs.whose({tty})().map(matches=>matches.map(()=>tty));
        }
        if(JSON.stringify(ids)!==JSON.stringify(app.windows.id()))continue;
        if(Array.isArray(groups)&&groups.every(tabs=>tabs===null||Array.isArray(tabs))){
          if(groups.length===ids.length)return rows(ids,groups);
          if(groups.length===real.length)return rows(real,groups);
        }
      }
      // Never fan out to unrelated windows on the approval/input path.
      if(tty!==undefined)return [];
      const ids=realWindowIDs(app.windows.id());
      return rows(ids,ids.map(id=>app.windows.byId(id).tabs.tty()));
    }
    function tabsAt(row){
      const window=app.windows.byId(row.windowID),matches=window.tabs.whose({tty:row.tty})();
      return {window,matches};
    }
    """
    static let inputTabs = addressedTabs + """

    function inputTabs(tty,unique){
      try{
        const rows=tabAddresses(tty).filter(row=>row.tty===tty);
        if(unique && rows.length!==1)return [];
        return rows.flatMap(row=>tabsAt(row).matches);
      }catch(error){
        if(Number(error.errorNumber||error.number)===-1728)return [];
        throw error;
      }
    }
    """
    static let inventory = addressedTabs + """

    function inventory(){
      const rows=tabAddresses();
      if(rows.length>4095||rows.some(({tty})=>typeof tty!=='string'||!/^\\/dev\\/ttys[0-9]+$/.test(tty)))
        throw Error('Terminal 탭을 구분하지 못했습니다.');
      return rows;
    }
    function uniqueRow(rows,tty){
      const matches=rows.filter(row=>row.tty===tty);
      return matches.length===1 ? matches[0] : null;
    }
    function exactTab(row){
      const {window,matches}=tabsAt(row);
      if(matches.length!==1||matches[0].tty()!==row.tty)throw Error('선택할 Terminal 탭이 닫혔거나 이동했습니다.');
      return {window,tab:matches[0]};
    }
    """
    static let matchingTab = """
    function matchingTab(tty){
      const groups=app.windows.tabs.whose({tty})();
      if(!Array.isArray(groups)||groups.length>512||groups.some(tabs=>!Array.isArray(tabs)))
        throw Error('새 Terminal 탭을 확인하지 못했습니다.');
      const matches=groups.flat();
      if(matches.length!==1||matches[0].tty()!==tty)throw Error('새 Terminal 탭을 확인하지 못했습니다.');
      return matches[0];
    }
    """
}

public struct TerminalProfileTabSnapshot:Codable,Equatable,Sendable {
    public var tty:String
    public var windowID:UInt32
    public var windowOrder:Int
    public var tabOrder:Int
    public var selected:Bool
    public var settingsName:String?
    public var customTitle:String?
    public var bounds:TerminalWindowBounds?
    public var tabLabel:String?
    public var windowTitle:String?
    public var selectedTTY:String?
    var sourceProcess: TerminalProcessIdentity?
    var sourceWindowID: UInt32?
    public init(tty:String,windowID:UInt32,windowOrder:Int,tabOrder:Int,selected:Bool=false,settingsName:String?=nil,customTitle:String?=nil,selectedTTY:String?=nil) {
        self.tty=tty;self.windowID=windowID;self.windowOrder=windowOrder;self.tabOrder=tabOrder;self.selected=selected;self.settingsName=settingsName;self.customTitle=customTitle
        self.selectedTTY=selectedTTY
    }
}

public enum TerminalProfileTopology {
    public static func focusScript(tty:String,windowID:UInt32? = nil,previous:TerminalWindowMetadata? = nil) throws -> String {
        guard TerminalProfileLauncher.validTTY(tty),windowID.map({$0>0}) ?? true else {throw AppError.message("선택할 Terminal 탭을 확인하지 못했습니다.")}
        let target=try AutomationScript.literal(tty)
        let preceding=try AutomationScript.literal(previous.map {["tty":$0.tty,"windowID":$0.windowID] as JSONObject} as Any? ?? NSNull())
        let lookup:String
        if let windowID {
            lookup="""
            const wantedWindow=app.windows.byId(\(windowID));
            if(!wantedWindow.exists()||Number(wantedWindow.id())!==\(windowID))throw Error('선택할 Terminal 창이 닫혔거나 바뀌었습니다.');
            for(const tab of wantedWindow.tabs.whose({tty:wanted})())matches.push({window:wantedWindow,tab});
            if(previous!==null){
              const window=app.windows.byId(previous.windowID);
              if(window.exists())for(const tab of window.tabs.whose({tty:previous.tty})())prior.push({window,tab});
            }
            """
        } else {
            lookup="""
            for(const window of app.windows())for(const tab of window.tabs()){
              const tty=tab.tty();if(tty===wanted)matches.push({window,tab});
              if(previous!==null&&tty===previous.tty)prior.push({window,tab});
            }
            """
        }
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),wanted=\(target),previous=\(preceding),matches=[],prior=[];
          \(lookup)
          if(previous!==null&&(prior.length!==1||Number(prior[0].window.id())!==previous.windowID||
             prior[0].tab.tty()!==previous.tty||prior[0].window.selectedTab().tty()!==previous.tty||!prior[0].tab.selected()||prior[0].window.miniaturized()||!app.frontmost()))
            throw Error('확인 중 Terminal 선택이 바뀌었습니다. 현재 탭을 확인한 뒤 다시 불러와주세요.');
          if(matches.length!==1||matches[0].tab.tty()!==wanted)throw Error('선택할 Terminal 탭이 닫혔거나 이동했습니다.');
          const {window,tab}=matches[0];window.miniaturized=false;window.selectedTab=tab;window.index=1;app.activate();
          return JSON.stringify({tty:wanted,windowID:Number(window.id()),selected:window.selectedTab().tty()===wanted&&tab.selected(),minimized:window.miniaturized()});
        })();
        """
    }
    public static func script(ttys:[String], includeAll:Bool = false) throws -> String {
        let targets=try AutomationScript.literal(ttys)
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),wanted=new Set(\(targets)),result=[];
          if(!app.running())throw Error('Terminal이 실행 중이 아닙니다.');
          \(TerminalProfileScriptQueries.windowIDs)
          const windows=app.windows,ids=windows.id(),real=realWindowIDs(ids);
          const readTTYs=()=>real.length===ids.length ? windows.tabs.tty() : real.map(id=>windows.byId(id).tabs.tty());
          const ttys=readTTYs();
          if(!Array.isArray(ttys)||ttys.length!==real.length||ttys.some(tabs=>!Array.isArray(tabs)))
            throw Error('Terminal 창·탭 구성을 확인하지 못했습니다.');
          function bulk(query){
            if(real.length!==ids.length)return null;
            try {const values=query(windows);return Array.isArray(values)&&values.length===real.length ? values:null;}
            catch(error){if(error.errorNumber!==-1728)throw error;return null;}
          }
          const selected=bulk(w=>w.selectedTab.tty()),settings=bulk(w=>w.tabs.currentSettings.name()),titles=bulk(w=>w.tabs.customTitle());
          const windowNames=real.length===ids.length ? windows.name() : real.map(id=>windows.byId(id).name());
          const allLabels=titles || real.map(id=>windows.byId(id).tabs.customTitle());
          real.forEach((windowID,w)=>{
            const tabs=ttys[w];
            if(!tabs.length || (!\(includeAll) && !tabs.some(tty=>wanted.has(tty))))return;
            const window=windows.byId(windowID);
            let active;
            if(selected)active=selected[w];
            else {const tab=window.selectedTab();active=tab ? tab.tty():null;}
            const names=settings ? settings[w]:window.tabs.currentSettings.name();
            const labels=allLabels[w];
            if(![names,labels].every(c=>Array.isArray(c)&&c.length===tabs.length)||(active!=null&&!tabs.includes(active)))
              throw Error('Terminal 탭 순서가 바뀌었습니다.');
            tabs.forEach((tty,t)=>{
              if(\(includeAll)||wanted.has(tty))result.push({tty,windowID,windowOrder:w,tabOrder:t,selected:tty===active,
                tabLabel:labels[t]||null,windowTitle:windowNames[w],selectedTTY:active,settingsName:names[t],customTitle:labels[t]||null});
            });
          });
          if(JSON.stringify(ids)!==JSON.stringify(windows.id())||JSON.stringify(ttys)!==JSON.stringify(readTTYs()))
            throw Error('Terminal 창·탭 구성이 바뀌었습니다.');
          return JSON.stringify(result);
        })();
        """
    }

    static func readRows(_ ttys:[String]?, timeout:TimeInterval) throws -> [TerminalProfileTabSnapshot] {
        let text=try AutomationScript.run(script(ttys:ttys ?? [],includeAll:true),app:"Terminal",denied:.permissionDenied,timeout:timeout,readOnly:true)
        let all = try JSONDecoder().decode([TerminalProfileTabSnapshot].self,from:Data(text.utf8))
        return try normalizedRows(all, ttys: ttys)
    }

    static func normalizedRows(_ source: [TerminalProfileTabSnapshot], ttys: [String]?) throws -> [TerminalProfileTabSnapshot] {
        var all = source
        var windowsByTitle: [String: Set<UInt32>] = [:], counts: [String: Int] = [:]
        for index in all.indices {
            if let title = all[index].windowTitle {
                let key = TerminalProfileTabTitles.identity(title,window:true)
                all[index].windowTitle = key
                windowsByTitle[key,default:[]].insert(all[index].windowID)
            }
            if let label = all[index].tabLabel {
                let key = TerminalProfileTabTitles.stable(label)
                all[index].tabLabel = key
                counts[key,default:0] += 1
            }
        }
        let wanted = ttys.map { Set($0) }
        let rows = all.filter { wanted?.contains($0.tty) ?? true }.map { item in
            var row=item
            if let title=row.windowTitle, windowsByTitle[title]?.count != 1 {row.windowTitle=nil}
            if let label=row.tabLabel, counts[label] != 1 {row.tabLabel=nil}
            return row
        }
        if let ttys, rows.count != ttys.count || Set(rows.map(\.tty)) != Set(ttys) || Set(ttys).count != ttys.count {
            throw AppError.message("Terminal 창·탭 구성이 바뀌었습니다. 다시 불러와주세요.")
        }
        return rows
    }

    public static func read(ttys:[String]) throws -> [TerminalProfileTabSnapshot] {
        try read(ttys: ttys, availableOnly: false)
    }

    private static func read(ttys:[String], availableOnly:Bool) throws -> [TerminalProfileTabSnapshot] {
        guard !ttys.isEmpty else {return []}
        let gate=AutomationIPC.shared,owner=try TerminalProcessLookup.running()
        let reader=try TerminalNativeTabReader.terminal(owner:owner)
        let timeout=min(45,max(8,Double(ttys.count)*1.5))
        func capture(_ read: () throws -> [TerminalProfileTabSnapshot]) throws -> [TerminalProfileTabSnapshot] {
            var rows=try read()
            let windows=CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
            let frames=TerminalProfileWindowPlacement.frames(windows,owner:owner.pid)
            for index in rows.indices {
                rows[index].bounds=frames[rows[index].windowID]
                rows[index].sourceProcess=owner
            }
            let captured=try reader.capture(rows, availableOnly: availableOnly)
            let final=try read()
            let verified=Dictionary(uniqueKeysWithValues:final.map { ($0.tty,$0) })
            guard rows.allSatisfy({ row in
                guard let current=verified[row.tty] else {return false}
                return current.windowID==row.windowID && current.windowOrder==row.windowOrder && current.tabOrder==row.tabOrder && current.selectedTTY==row.selectedTTY &&
                    current.windowTitle==row.windowTitle && current.tabLabel==row.tabLabel
            }) else {throw AppError.message("읽는 동안 Terminal 창·탭 배치가 바뀌었습니다. 배치를 다시 읽어주세요.")}
            guard TerminalProcessLookup.identity(pid: owner.pid) == owner else { throw TerminalProfileAccessError.terminalNotRunning }
            return captured
        }
        // Saving a profile only observes the layout. Release the host slot
        // between native properties and throughout the accessibility scan.
        if availableOnly {
            return try capture { try TerminalAppleEvents.profileRows(owner: owner, ttys: ttys) }
        }
        return try gate.run(host:"Terminal",readOnly:true,budget:timeout+8,admissionWait:3) {
            try capture { try readRows(ttys,timeout:timeout) }
        }
    }

    static func readForProfile(ttys:[String]) async throws -> [TerminalProfileTabSnapshot] {
        let work=Task.detached(priority:.userInitiated) {try read(ttys:ttys, availableOnly:true)}
        return try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
    }
    public static func apply(_ snapshots:[TerminalProfileTabSnapshot],to candidates:[TerminalProfileCandidate], availableOnly:Bool = false) throws -> [TerminalProfileCandidate] {
        let terminal=candidates.filter {$0.entry.host == .terminal && $0.tty != nil}
        let wanted=Set(terminal.compactMap(\.tty)),rows=snapshots.filter {wanted.contains($0.tty)}
        guard terminal.count==wanted.count,availableOnly || rows.count==wanted.count,Set(rows.map(\.tty)).count==rows.count,
              rows.allSatisfy({$0.windowID>0 && (0..<512).contains($0.windowOrder)}) else {throw AppError.message("Terminal 창·탭 구성을 확인하지 못했습니다. 창을 다시 불러와주세요.")}
        let nativeGroups=Dictionary(grouping:snapshots,by:\.windowID)
        guard Set(nativeGroups.values.compactMap {$0.first?.windowOrder}).count==nativeGroups.count,
              nativeGroups.values.allSatisfy({group in Set(group.map(\.windowOrder)).count==1 && Set(group.map(\.tabOrder)).count==group.count && group.filter(\.selected).count<=1}) else {
            throw AppError.message("Terminal 창·탭 구성이 바뀌었습니다. 현재 창을 다시 불러와주세요.")
        }
        // Saved window numbers refer to the full inventory even when only one row is being saved.
        let groups = nativeGroups.mapValues { _ in UUID() }
        var result=candidates
        for index in result.indices {
            guard result[index].entry.host == .terminal,let tty=result[index].tty,let row=rows.first(where:{$0.tty==tty}),let group=groups[row.windowID] else {continue}
            result[index].entry.terminalTab=try TerminalProfileTabLayout(window:group,windowOrder:row.windowOrder,tabOrder:row.tabOrder,selected:row.selected,settingsName:row.settingsName,customTitle:row.customTitle,bounds:row.bounds).validated()
            if TerminalProfileLauncher.validTTY(row.tty) {
                result[index].entry.terminalTab?.sourceWindowID = row.sourceWindowID ?? row.windowID
                result[index].entry.terminalTab?.sourceTTY = row.tty
                result[index].entry.terminalTab?.sourceProcess = row.sourceProcess
            }
        }
        return result.enumerated().sorted {left,right in
            let a=left.element.entry.terminalTab,b=right.element.entry.terminalTab
            return (a?.windowOrder ?? 512,a?.tabOrder ?? left.offset,left.offset)<(b?.windowOrder ?? 512,b?.tabOrder ?? right.offset,right.offset)
        }.map(\.element)
    }
}

/// Freeze window numbers for one restore so opening a tab cannot renumber
/// the destination of the next saved conversation.
package struct TerminalProfileSlots: Decodable, Sendable {
    struct Window: Decodable, Equatable, Sendable { let id: UInt32; let ttys: [String] }
    let windows: [Window]
    package var owner: TerminalProcessIdentity?
    package var shellDirectories: [String: String] = [:]
    // Each member's Apple Event window ID maps to the complete physical tab order.
    // Unobserved or ambiguous strips have no entry.
    private var physicalTabs: [UInt32: [String]] = [:]
    private enum CodingKeys: String, CodingKey { case windows }

    static func read(layouts: [TerminalProfileTabLayout] = []) throws -> Self {
        let script = """
        (() => {
          const app = Application('com.apple.Terminal');
          if (!app.running()) return JSON.stringify({windows:[]});
          \(TerminalProfileScriptQueries.inventory)
          const ids=realWindowIDs(app.windows.id()),byID=new Map(ids.map(id=>[id,[]]));
          for(const row of inventory()) {
            if(!byID.has(row.windowID))throw Error('Terminal 창 구성이 바뀌었습니다.');
            byID.get(row.windowID).push(row.tty);
          }
          return JSON.stringify({windows:ids.map(id=>({id,ttys:byID.get(id)}))});
        })();
        """
        func readWindows() throws -> Self {
            let text = try TerminalProfileLaunchObservation.read {
                try AutomationScript.run(script, app: "Terminal", denied: .permissionDenied, timeout: 6, readOnly: true)
            }
            return try JSONDecoder().decode(Self.self, from: Data(text.utf8))
        }
        let owner = try? TerminalProcessLookup.running()
        var result = try readWindows()
        result.owner = owner
        guard !result.windows.isEmpty else { return result }
        guard let owner, TerminalProcessLookup.identity(pid: owner.pid) == owner else { throw TerminalProfileAccessError.terminalNotRunning }
        let candidateOrders = Set(layouts.filter { result.originalWindow(for: $0) == nil }.map(\.windowOrder))
        let hasSiblings = Set(layouts.map(\.window)).count < layouts.count
        guard !candidateOrders.isEmpty || hasSiblings,
              let reader = try? TerminalNativeTabReader.terminal(owner: owner),
              let visible = try? reader.layoutWindows(),
              let after = try? readWindows(), result.windows == after.windows else { return result }
        result.resolvePhysicalTabs(standalone: visible.standalone, groups: visible.groups)
        let candidateTTYs = Set(candidateOrders.filter(result.windows.indices.contains).flatMap { result.physicalTabs[result.windows[$0].id] ?? [] })
        guard !candidateTTYs.isEmpty, let records = try? ProcessDiscovery.read() else { return result }
        let byTTY = Dictionary(grouping: records, by: \.tty)
        var shells: [String: Int32] = [:]
        for tty in candidateTTYs where TerminalProfileLauncher.validTTY(tty) {
            let device = String(tty.dropFirst(5))
            if let shell = SessionExitRecovery.foregroundShell(in: byTTY[device] ?? [], tty: device) { shells[tty] = shell.pid }
        }
        let directories = ProcessDiscovery.workingDirectories(pids: Array(shells.values))
        result.shellDirectories = shells.compactMapValues { directories[$0] }
        return result
    }

    /// AppKit exposes the active scripting window ID for a tab strip. Every
    /// inactive AX radio button also points at that active ID. Only a unique
    /// unaccounted slot can identify the other window without selecting a tab.
    package mutating func resolvePhysicalTabs(standalone: Set<UInt32>, groups: [UInt32: TerminalNativeTabGroup]) {
        physicalTabs.removeAll(keepingCapacity: true)
        var remaining: [Window] = []
        let visible = standalone.union(groups.keys)
        for window in windows {
            if standalone.contains(window.id) || groups[window.id]?.tabs.count == 1 {
                physicalTabs[window.id] = window.ttys
            } else { remaining.append(window) }
        }
        guard remaining.count == 2,
              let active = remaining.first(where: { groups[$0.id]?.tabs.count == 2 }),
              let hidden = remaining.first(where: { !visible.contains($0.id) }),
              let group = groups[active.id], group.isValid,
              let selected = group.tabs.firstIndex(of: group.selected),
              visible.isSubset(of: Set(windows.map(\.id))),
              active.ttys.count == 1, hidden.ttys.count == 1 else { return }
        let ordered = selected == 0 ? active.ttys + hidden.ttys : hidden.ttys + active.ttys
        physicalTabs[active.id] = ordered
        physicalTabs[hidden.id] = ordered
    }

    private func uniqueWindow(for tty: String) -> Window? {
        let matches = windows.filter { $0.ttys.contains(tty) }
        guard matches.count == 1, matches[0].ttys.filter({ $0 == tty }).count == 1 else { return nil }
        return matches[0]
    }

    private func originalWindow(for layout: TerminalProfileTabLayout) -> Window? {
        guard let owner, layout.sourceProcess == owner, let id = layout.sourceWindowID, let tty = layout.sourceTTY else { return nil }
        return windows.first { $0.id == id && $0.ttys.contains(tty) }
    }

    static func sameDirectory(_ observed: String?, _ saved: String) -> Bool {
        guard let observed, observed.hasPrefix("/"), saved.hasPrefix("/") else { return false }
        return observed == saved || URL(fileURLWithPath: observed).resolvingSymlinksInPath().standardizedFileURL.path
            == URL(fileURLWithPath: saved).resolvingSymlinksInPath().standardizedFileURL.path
    }

    package func destination(_ layout: TerminalProfileTabLayout, anchor: String?, savedDirectories: [Int: String],
                             siblings: [TerminalProfileTabLayout] = []) -> (tty: String?, anchor: String?, windowID: UInt32?, requiredDirectory: String?) {
        let original = originalWindow(for: layout)
        if anchor == nil, let original { return (layout.sourceTTY, nil, original.id, nil) }
        // If a saved sibling survived, start in its window even when this entry's own tab disappeared.
        let groupAnchor = anchor ?? siblings.first(where: { originalWindow(for: $0) != nil })?.sourceTTY
        let window: Window
        let tabs: [String]
        if let groupAnchor {
            guard let anchored = uniqueWindow(for: groupAnchor) else { return (nil, groupAnchor, nil, nil) }
            window = anchored
            tabs = physicalTabs[anchored.id] ?? []
            if let original, let tty = layout.sourceTTY, original.id == anchored.id || physicalTabs[original.id]?.contains(groupAnchor) == true {
                return (tty, groupAnchor, original.id, nil)
            }
        } else {
            guard windows.indices.contains(layout.windowOrder), !savedDirectories.isEmpty else { return (nil, nil, nil, nil) }
            window = windows[layout.windowOrder]
            guard let complete = physicalTabs[window.id], !complete.isEmpty,
                  complete.allSatisfy({ shellDirectories[$0] != nil && uniqueWindow(for: $0) != nil }),
                  savedDirectories.allSatisfy({ slot, cwd in
                      complete.indices.contains(slot) && Self.sameDirectory(shellDirectories[complete[slot]], cwd)
                  }) else { return (nil, nil, nil, nil) }
            tabs = complete
        }
        guard tabs.indices.contains(layout.tabOrder), tabs[layout.tabOrder] != groupAnchor,
              let target = uniqueWindow(for: tabs[layout.tabOrder]), let cwd = savedDirectories[layout.tabOrder],
              Self.sameDirectory(shellDirectories[tabs[layout.tabOrder]], cwd) else {
            return (nil, groupAnchor ?? window.ttys.last, window.id, nil)
        }
        return (tabs[layout.tabOrder], groupAnchor ?? window.ttys.last, target.id, cwd)
    }
}

public enum TerminalProfileTabOpener {
    struct Prepared:Codable, Sendable {var tty:String;var windowID:UInt32;var ttys:[String]}
    private static let lock=NSLock()
    public static func prepareScript(anchorTTY:String,settingsName:String? = nil,select:Bool = true) throws -> String {
        guard TerminalProfileLauncher.validTTY(anchorTTY) else {throw AppError.message("원래 Terminal 탭을 확인하지 못했습니다.")}
        let wanted=try AutomationScript.literal(anchorTTY)
        let settings=try AutomationScript.literal(settingsName as Any? ?? NSNull())
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),wanted=\(wanted),settings=\(settings);
          if(settings!==null&&!app.settingsSets.byName(settings).exists())throw Error('저장한 Terminal 설정 프로필이 없습니다.');
          \(TerminalProfileScriptQueries.inventory)
          const rows=inventory(),anchor=uniqueRow(rows,wanted),ttys=rows.map(row=>row.tty);
          if(!anchor)throw Error('원래 Terminal 탭이 닫혔거나 이동했습니다.');
          const {window,tab}=exactTab(anchor);
          \(select ? "window.miniaturized=false;window.selectedTab=tab;window.index=1;app.activate();" : "")
          return JSON.stringify({tty:wanted,windowID:Number(window.id()),ttys});
        })();
        """
    }
    public static func confirmationScript(anchorTTY:String,windowID:UInt32,previousTTYs:[String], profile:Bool = false) throws -> String {
        let target=try AutomationScript.literal(["anchor":anchorTTY,"windowID":windowID,"previous":previousTTYs] as JSONObject)
        return """
        (()=>{
          const app=Application('com.apple.Terminal'),target=\(target),previous=new Set(target.previous);
          \(TerminalProfileScriptQueries.inventory)
          const all=inventory();
          const anchor=uniqueRow(all,target.anchor),ttys=all.map(item=>item.tty);
          if(!anchor||anchor.windowID!==target.windowID\(profile ? "" : "||!target.previous.every(tty=>ttys.includes(tty))"))throw Error('원래 탭 구성이 바뀌었습니다.');
          const added=all.filter(item=>!previous.has(item.tty));
          if(added.length>1)throw Error('새 탭이 여러 개여서 입력 대상을 확인하지 못했습니다.');
          if(!added.length)return 'null';
          const {window,tab}=exactTab(added[0]);
          return JSON.stringify({tty:tab.tty(),windowID:Number(window.id())});
        })();
        """
    }
    package static func sameWindowAfterAddingTab(anchor: UInt32, added: UInt32, before: Set<UInt32>, after: Set<UInt32>) -> Bool {
        before.contains(anchor) && !after.contains(anchor) && !before.contains(added) && after.contains(added)
    }

    public static func openForProfile(anchorTTY: String, settingsName: String?, expectedWindowID: UInt32? = nil,
                                     opened: (String, UInt32) -> Void = { _,_ in }) throws -> String {
        try openForProfile(anchorTTY: anchorTTY, settingsName: settingsName, expectedWindowID: expectedWindowID,
                           pending: nil, remember: { _ in }, opened: opened)
    }

    struct Pending: Sendable {
        let owner: TerminalProcessIdentity
        let initial: Prepared
        let windows: Set<UInt32>
    }

    static func openForProfile(anchorTTY: String, settingsName: String?, expectedWindowID: UInt32?, pending: Pending?,
                               remember: (Pending) -> Void, opened: (String, UInt32) -> Void) throws -> String {
        var posted = pending != nil
        do {
            let owner = try TerminalProcessLookup.running()
            let reader = try TerminalNativeTabReader.terminal(owner: owner)
            func run(_ body: String) throws -> String {
                try TerminalProfileLaunchObservation.read {
                    try AutomationScript.run(body, app: "Terminal", denied: .permissionDenied, timeout: 6, readOnly: true)
                }
            }
            let initial: Prepared
            var before: Set<UInt32>
            if let pending {
                guard pending.owner == owner && pending.initial.tty == anchorTTY else {
                    throw AppError.message("새 탭을 요청했던 Terminal 창이 닫혔습니다.")
                }
                initial = pending.initial
                before = pending.windows
            } else {
                initial = try JSONDecoder().decode(Prepared.self, from: Data(run(prepareScript(anchorTTY: anchorTTY, settingsName: settingsName, select: false)).utf8))
                guard initial.tty == anchorTTY, initial.ttys.contains(anchorTTY), expectedWindowID == nil || expectedWindowID == initial.windowID else {
                    throw AppError.message("탭을 추가할 원래 창이 닫혔거나 기준 탭이 이동했습니다.")
                }
                before = []
                for attempt in 0..<3 {
                    do {
                        let windows = try reader.displayedWindows()
                        before = Set(windows.keys)
                        // The mutation owns an input slot. Verification and settling
                        // happen after releasing it so approvals can run independently.
                        let state = Pending(owner: owner, initial: initial, windows: before)
                        let postedAction = OSAllocatedUnfairLock(initialState: false)
                        defer {
                            if postedAction.withLock({ $0 }) { remember(state); posted = true }
                        }
                        do {
                            try TerminalProfileLaunchObservation.input(host: "Terminal", budget: 6) {
                                try reader.newTab(in: initial.windowID, windows: windows) {
                                    postedAction.withLock { $0 = true }
                                }
                            }
                        } catch let error as AutomationIPC.Failure {
                            // A timed-out worker may still be inside the final AX call.
                            postedAction.withLock { $0 = true }
                            throw error
                        }
                        break
                    } catch {
                        if posted { break } // Observe a possibly delivered action without posting again.
                        guard attempt < 2, !(error is CancellationError), !(error is TerminalProfileAccessError) else { throw error }
                        Thread.sleep(forTimeInterval: 0.2 * Double(attempt + 1))
                    }
                }
            }
            struct Added: Decodable { let tty: String; let windowID: UInt32 }
            let query = try confirmationScript(anchorTTY: anchorTTY, windowID: initial.windowID, previousTTYs: initial.ttys, profile: true)
            // Once the tty is known, the launcher waits for its shell using the kernel.
            let added: Added = try TerminalProfileLaunchObservation.wait(timeout: 5, message: "같은 창의 새 탭을 확인하지 못했습니다.") {
                try JSONDecoder().decode(Added?.self, from: Data(run(query).utf8))
            }
            guard TerminalProfileLauncher.validTTY(added.tty), !initial.ttys.contains(added.tty),
                  TerminalProcessLookup.identity(pid: owner.pid) == owner else {
                throw AppError.message("새 Terminal 탭의 장치가 바뀌었습니다.")
            }
            if added.windowID != initial.windowID {
                try TerminalProfileReadiness.wait(message: "원래 창에 추가된 탭을 아직 확인하지 못했습니다.") {
                    Self.sameWindowAfterAddingTab(anchor: initial.windowID, added: added.windowID,
                        before: before, after: Set(try reader.displayedWindows().keys)) ? true : nil
                }
            }
            opened(added.tty, added.windowID)
            return added.tty
        } catch {
            throw TerminalProfileLaunchFailure(.notSent, posted ? .unknown : .unchanged, error.localizedDescription)
        }
    }

    public static func open(anchorTTY:String,settingsName:String? = nil,environment suppliedEnvironment:TerminalKeyboard.Environment? = nil,
                            nativeGroupReader:(() throws -> TerminalNativeTabGroup?)? = nil,
                            nativeTabSelector:((TerminalNativeTabGroup,TerminalNativeTabGroup) throws -> Void)? = nil) throws -> String {
        let open = {
            try openVerified(anchorTTY:anchorTTY,settingsName:settingsName,environment:suppliedEnvironment,
                             nativeGroupReader:nativeGroupReader,nativeTabSelector:nativeTabSelector)
        }
        if suppliedEnvironment == nil {
            return try AutomationIPC.shared.runInput(host:"Terminal",budget:12,admissionWait:3,body:open)
        }
        return try open()
    }

    private static func openVerified(anchorTTY:String,settingsName:String?,environment suppliedEnvironment:TerminalKeyboard.Environment?,
                                     nativeGroupReader:(() throws -> TerminalNativeTabGroup?)?,
                                     nativeTabSelector:((TerminalNativeTabGroup,TerminalNativeTabGroup) throws -> Void)?) throws -> String {
        var environment=suppliedEnvironment ?? .live
        if suppliedEnvironment == nil {
            environment.run={try AutomationScript.run($0,app:"Terminal",denied:.permissionDenied,timeout:8)}
        }
        var posted=false
        var stage="Terminal 연결 준비"
        guard lock.lock(before:Date().addingTimeInterval(3)) else {throw RemoteHTTPError(409,"다른 Terminal 탭 복원을 마친 뒤 다시 시도해주세요.",diagnostics:["delivery":"not_started"])}
        defer {lock.unlock()}
        let deadline=environment.clock()+8
        func check() throws {
            guard !environment.cancelled(),environment.clock()<deadline else {throw AppError.message("탭 복원 준비가 중단되었습니다.")}
            guard environment.postingAllowed() else {throw AppError.message("macOS가 AutoApprove의 새 탭 키 전달을 허용하지 않았습니다. 손쉬운 사용에서 이미 허용했다면 앱을 완전히 종료한 뒤 다시 열어주세요.")}
        }
        do {
            try check()
            let ownerIdentity=suppliedEnvironment == nil ? try TerminalProcessLookup.running():nil
            if let ownerIdentity {
                environment.metadata={try TerminalAppleEvents.profileWindowMetadata(tty:$0,owner:ownerIdentity)}
                environment.processes={try ProcessDiscovery.read(pid:ownerIdentity.pid)}
            }
            let nativeReader=nativeGroupReader == nil ? try TerminalNativeTabReader.terminal(owner:ownerIdentity):nil
            func nativeGroup() throws -> TerminalNativeTabGroup? {
                if let nativeGroupReader {return try nativeGroupReader()}
                return try nativeReader?.focusedGroup()
            }
            func selectNative(_ state:TerminalNativeTabGroup,from expected:TerminalNativeTabGroup,tty:String) throws {
                if let nativeTabSelector {try nativeTabSelector(state,expected)}
                else if suppliedEnvironment==nil,let nativeReader {try nativeReader.select(state,expected:expected)}
                else {_ = try environment.run(TerminalProfileLauncher.selectionScript(tty))}
            }
            stage="기존 창·탭 연결 확인"
            let initial=try JSONDecoder().decode(Prepared.self,from:Data(environment.run(prepareScript(anchorTTY:anchorTTY,settingsName:settingsName)).utf8))
            guard initial.tty==anchorTTY,initial.windowID>0,initial.ttys.count<4096,
                  initial.ttys.filter({$0==anchorTTY}).count==1,
                  let metadata=try environment.metadata(anchorTTY),metadata.windowID==initial.windowID,
                  metadata.tty==anchorTTY,metadata.ownerPID>0,metadata.ownerBundleID=="com.apple.Terminal",metadata.selected,!metadata.minimized,
                  environment.ownerBundle(metadata.ownerPID)=="com.apple.Terminal",
                  let owner=try environment.processes().first(where:{$0.pid==metadata.ownerPID}),!owner.started.isEmpty else {
                throw AppError.message("탭을 추가할 원래 Terminal 창을 확인하지 못했습니다.")
            }
            try TerminalProfileReadiness.wait(message:"탭을 추가할 Terminal 창의 선택을 확인하지 못했습니다.") {environment.focused(metadata) ? true:nil}
            let before=try nativeGroup()
            guard before?.isValid ?? true else {throw AppError.message("원래 Terminal 탭 묶음을 확인하지 못했습니다.")}
            let source=CGEventSource(stateID:.privateState)
            guard let source,let down=CGEvent(keyboardEventSource:source,virtualKey:17,keyDown:true),let up=CGEvent(keyboardEventSource:source,virtualKey:17,keyDown:false) else {throw AppError.message("새 탭 키를 준비하지 못했습니다.")}
            down.flags = .maskCommand;up.flags = []
            guard let fresh=try environment.metadata(anchorTTY),fresh.windowID==metadata.windowID,fresh.ownerPID==metadata.ownerPID,
                  fresh.ownerBundleID==metadata.ownerBundleID,fresh.tty==anchorTTY,fresh.selected,!fresh.minimized,
                  environment.focused(fresh),environment.ownerBundle(metadata.ownerPID)=="com.apple.Terminal",
                  try environment.processes().contains(where:{$0.pid==owner.pid && $0.started==owner.started}) else {
                throw AppError.message("선택한 Terminal 창이 바뀌어 탭을 열지 않았습니다.")
            }
            stage="새 탭 생성"
            try check();posted=true;try environment.postPair(owner.pid,down,up)
            stage="새 탭 연결 확인"
            let text=try environment.run(confirmationScript(anchorTTY:anchorTTY,windowID:initial.windowID,previousTTYs:initial.ttys))
            guard let object=try JSONSerialization.jsonObject(with:Data(text.utf8)) as? JSONObject,let tty=object["tty"] as? String,
                  let returnedWindow=object["windowID"] as? NSNumber,
                  TerminalProfileLauncher.validTTY(tty),!initial.ttys.contains(tty) else {throw AppError.message("새 Terminal 탭의 전달 결과를 확인하지 못했습니다.")}
            guard let newMetadata=try environment.metadata(tty),newMetadata.windowID==returnedWindow.uint32Value,newMetadata.tty==tty,newMetadata.ownerPID==metadata.ownerPID,
                  newMetadata.ownerBundleID=="com.apple.Terminal",newMetadata.selected,!newMetadata.minimized else {
                throw AppError.message("새 탭을 선택한 원래 Terminal 프로세스에서 확인하지 못했습니다.")
            }
            try TerminalProfileReadiness.wait(message:"새 Terminal 탭의 화면 반영을 확인하지 못했습니다.") {environment.focused(newMetadata) ? true:nil}
            stage="새 탭의 창 묶음 확인"
            let anchorIndex=before.flatMap {$0.tabs.firstIndex(of:$0.selected)} ?? 0
            func matchesAddition(_ value:TerminalNativeTabGroup)->Bool {
                guard value.isValid,value.tabs.count==(before?.tabs.count ?? 1)+1,
                      value.tabs.firstIndex(of:value.selected)==anchorIndex+1 else {return false}
                guard let before else {return true}
                guard !before.tabs.contains(value.selected) else {return false}
                let remaining=value.tabs.filter {$0 != value.selected}
                return before.tabs.enumerated().allSatisfy {index,tab in
                    !remaining.contains(tab) || remaining[index]==tab
                }
            }
            let added:TerminalNativeTabGroup?=try TerminalProfileReadiness.wait(message:"새 탭의 묶음과 순서를 확인하지 못했습니다.") {() throws -> TerminalNativeTabGroup?? in
                let value=try nativeGroup()
                if let value,matchesAddition(value) {return .some(value)}
                if value==nil,before==nil,newMetadata.windowID==initial.windowID {return .some(nil)}
                return nil
            }
            if let added, let before, added.addingOneTab(to:before),
               try nativeGroup()==added, environment.focused(newMetadata) {
                return tty
            }
            if let added {
                guard matchesAddition(added) else {throw AppError.message("새 탭의 묶음과 순서를 확인하지 못했습니다.")}
                var anchorGroup=added;anchorGroup.selected=added.tabs[anchorIndex]
                try selectNative(anchorGroup,from:added,tty:anchorTTY)
                guard let anchor=try environment.metadata(anchorTTY),anchor.windowID==initial.windowID,anchor.ownerPID==metadata.ownerPID,
                      anchor.tty==anchorTTY,anchor.ownerBundleID=="com.apple.Terminal",anchor.selected,!anchor.minimized else {throw AppError.message("새 탭이 원래 탭과 같은 창에 속하는지 확인하지 못했습니다.")}
                try TerminalProfileReadiness.wait(message:"새 탭이 원래 탭과 같은 창에 속하는지 확인하지 못했습니다.") {
                    guard environment.focused(anchor),let same=try nativeGroup(),same.id==added.id,same.tabs==added.tabs,
                          same.tabs.firstIndex(of:same.selected)==anchorIndex else {return nil as Bool?}
                    return true
                }
                try selectNative(added,from:anchorGroup,tty:tty)
                guard let target=try environment.metadata(tty),target.windowID==newMetadata.windowID,target.ownerPID==metadata.ownerPID,
                      target.tty==tty,target.ownerBundleID=="com.apple.Terminal",target.selected,!target.minimized else {
                    throw AppError.message("새 Terminal 탭이 바뀌어 대화 명령을 보내지 않았습니다.")
                }
                try TerminalProfileReadiness.wait(message:"새 Terminal 탭이 바뀌어 대화 명령을 보내지 않았습니다.") {
                    guard environment.focused(target),try nativeGroup()==added else {return nil as Bool?}
                    return true
                }
            } else {
                guard before==nil,newMetadata.windowID==initial.windowID else {throw AppError.message("같은 창의 새 탭을 확인하지 못했습니다. 개별 창으로 열지 않았습니다.")}
            }
            return tty
        }catch {
            var diagnostics=["command_delivery":"not_started"]
            if !posted {diagnostics["delivery"]="not_started"}
            else {diagnostics["tab_creation"]="unknown"}
            throw RemoteHTTPError(409,stage+": "+error.localizedDescription,diagnostics:diagnostics)
        }
    }
}
