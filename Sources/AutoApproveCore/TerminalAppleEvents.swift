import Foundation
import AppKit
import Carbon

private func aeCode(_ text: String) -> OSType { text.utf8.reduce(0) { ($0 << 8) | OSType($1) } }

private enum TerminalReadEventError: Error {
    case incompatible, timedOut, ambiguous
}

/// Terminal dictionary queries and explicit live-input window preparation.
/// Content batches contain only requested
/// exact TTY predicates and are accepted only while their TTY order stays stable;
/// individual fallback queries also carry an exact predicate. No tab index,
/// screen or process identity is cached. The injected transport keeps the
/// descriptor contract testable without sending Apple events.
public struct TerminalAppleEventReader {
    public typealias Sender = (NSAppleEventDescriptor, TimeInterval) throws -> NSAppleEventDescriptor
    private let send: Sender
    private let clock: () -> TimeInterval
    private let timeout: TimeInterval
    private let batchTitles: Bool
    private let batchContents: Bool
    private let titleBatchUnavailable: () -> Void
    private let contentsBatchUnavailable: () -> Void
    private let slowContentsBatch: () -> Void
    private let slowTitlesBatch: () -> Void
    private let diagnostics: RemoteTerminalPerformance?
    private let purpose: RemoteTerminalPerformance.NativePurpose
    private static let slowBatchThreshold: TimeInterval = 1.5
    private static let slowContentsThreshold: TimeInterval = 0.25
    // A window is only a search hint. Every read still includes the exact TTY predicate.
    package var windowHints: [String: UInt32] = [:]

    public init(timeout: TimeInterval = 8, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                batchTitles: Bool = true, titleBatchUnavailable: @escaping () -> Void = {},
                batchContents: Bool = true, contentsBatchUnavailable: @escaping () -> Void = {},
                slowContentsBatch: @escaping () -> Void = {},
                slowTitlesBatch: @escaping () -> Void = {},
                diagnostics: RemoteTerminalPerformance? = nil, purpose: RemoteTerminalPerformance.NativePurpose = .other,
                send: @escaping Sender) {
        self.timeout = timeout; self.clock = clock; self.send = send
        self.batchTitles = batchTitles; self.titleBatchUnavailable = titleBatchUnavailable
        self.batchContents = batchContents; self.contentsBatchUnavailable = contentsBatchUnavailable
        self.slowContentsBatch = slowContentsBatch; self.slowTitlesBatch = slowTitlesBatch
        self.diagnostics = diagnostics; self.purpose = purpose
    }

    private func object(_ kind: String, form: String, selector: NSAppleEventDescriptor, container: NSAppleEventDescriptor = .null()) throws -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(.init(typeCode: aeCode(kind)), forKeyword: aeCode("want"))
        record.setDescriptor(.init(enumCode: aeCode(form)), forKeyword: aeCode("form"))
        record.setDescriptor(selector, forKeyword: aeCode("seld"))
        record.setDescriptor(container, forKeyword: aeCode("from"))
        guard let descriptor = record.coerce(toDescriptorType: aeCode("obj ")) else { throw TerminalReadEventError.incompatible }
        return descriptor
    }

    private func property(_ name: String, of container: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        try object("prop", form: "prop", selector: .init(typeCode: aeCode(name)), container: container)
    }

    private func comparison(_ path:[String],_ value:NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        guard var left=NSAppleEventDescriptor(descriptorType:aeCode("exmn"),data:Data()) else {throw TerminalReadEventError.incompatible}
        for name in path {left=try property(name,of:left)}
        let record=NSAppleEventDescriptor.record()
        record.setDescriptor(.init(enumCode:aeCode("=   ")),forKeyword:aeCode("relo"))
        record.setDescriptor(left,forKeyword:aeCode("obj1"));record.setDescriptor(value,forKeyword:aeCode("obj2"))
        guard let result=record.coerce(toDescriptorType:aeCode("cmpd")) else {throw TerminalReadEventError.incompatible}
        return result
    }

    private func inputWindows(tty:String,ready:Bool,windowID:UInt32?=nil) throws -> NSAppleEventDescriptor {
        let terms=NSAppleEventDescriptor.list()
        terms.insert(try comparison(["tcnt","ttty"],.init(string:tty)),at:1)
        if ready {
            terms.insert(try comparison(["tcnt","tbsl"],.init(boolean:true)),at:terms.numberOfItems+1)
            terms.insert(try comparison(["pmnd"],.init(boolean:false)),at:terms.numberOfItems+1)
        }
        if let windowID {terms.insert(try comparison(["ID  "],.init(int32:Int32(windowID))),at:terms.numberOfItems+1)}
        let logical=NSAppleEventDescriptor.record()
        logical.setDescriptor(.init(enumCode:aeCode("AND ")),forKeyword:aeCode("logc"))
        logical.setDescriptor(terms,forKeyword:aeCode("term"))
        guard let test=logical.coerce(toDescriptorType:aeCode("logi")) else {throw TerminalReadEventError.incompatible}
        return try object("cwin",form:"test",selector:test)
    }

    private func matching(_ kind: String, property path: [String], tty: String, container: NSAppleEventDescriptor = .null()) throws -> NSAppleEventDescriptor {
        try matching(kind, property: path, ttys: [tty], container: container)
    }

    private func matching(_ kind: String, property path: [String], ttys: [String], container: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        guard var left = NSAppleEventDescriptor(descriptorType: aeCode("exmn"), data: Data()) else { throw TerminalReadEventError.incompatible }
        for name in path { left = try property(name, of: left) }
        let terms = NSAppleEventDescriptor.list()
        for tty in ttys {
            let comparison = NSAppleEventDescriptor.record()
            comparison.setDescriptor(.init(enumCode: aeCode("=   ")), forKeyword: aeCode("relo"))
            comparison.setDescriptor(left, forKeyword: aeCode("obj1"))
            comparison.setDescriptor(.init(string: tty), forKeyword: aeCode("obj2"))
            guard let term = comparison.coerce(toDescriptorType: aeCode("cmpd")) else { throw TerminalReadEventError.incompatible }
            terms.insert(term, at: terms.numberOfItems + 1)
        }
        let test: NSAppleEventDescriptor
        if terms.numberOfItems == 1 { test = terms.atIndex(1)! }
        else {
            let logical = NSAppleEventDescriptor.record()
            logical.setDescriptor(.init(enumCode: aeCode("OR  ")), forKeyword: aeCode("logc"))
            logical.setDescriptor(terms, forKeyword: aeCode("term"))
            guard let value = logical.coerce(toDescriptorType: aeCode("logi")) else { throw TerminalReadEventError.incompatible }
            test = value
        }
        return try object(kind, form: "test", selector: test, container: container)
    }

    private func strings(_ value: NSAppleEventDescriptor, depth: Int = 0) throws -> [String] {
        guard depth < 8, value.numberOfItems <= 4096 else { throw TerminalReadEventError.incompatible }
        if value.descriptorType == aeCode("list") {
            guard value.numberOfItems > 0 else { return [] }
            return try (1...value.numberOfItems).flatMap { index in
                guard let item = value.atIndex(index) else { throw TerminalReadEventError.incompatible }
                return try strings(item, depth: depth + 1)
            }
        }
        guard ["utxt", "utf8", "TEXT"].contains(where: { value.descriptorType == aeCode($0) }),
              let text = value.stringValue else { throw TerminalReadEventError.incompatible }
        return [text]
    }

    private func windowIDs(_ value: NSAppleEventDescriptor, depth: Int = 0) throws -> [UInt32] {
        guard depth < 8, value.numberOfItems <= 4096 else { throw TerminalReadEventError.incompatible }
        if value.descriptorType == aeCode("list") {
            guard value.numberOfItems > 0 else { return [] }
            return try (1...value.numberOfItems).flatMap { index in
                guard let item = value.atIndex(index) else { throw TerminalReadEventError.incompatible }
                return try windowIDs(item, depth: depth + 1)
            }
        }
        guard value.descriptorType == aeCode("long"), value.int32Value > 0 else { throw TerminalReadEventError.incompatible }
        return [UInt32(value.int32Value)]
    }

    /// Exact selected-TTY predicates keep profile checks independent of the
    /// number of unrelated tabs. No osascript process or title/content scan.
    public func selectedWindow(tty:String) throws -> UInt32? {
        try autoreleasepool {
            let windows=try inputWindows(tty:tty,ready:true)
            let deadline=clock()+timeout
            func get(_ subject:NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
                try Task.checkCancellation()
                let remaining=deadline-clock()
                guard remaining>0 else {throw TerminalReadEventError.timedOut}
                return try send(subject,remaining)
            }
            // Evaluate the exact TTY, selection and minimized state in the
            // same query instead of four serial application round trips.
            let ids=try windowIDs(get(property("ID  ",of:windows)))
            return ids.count==1 ? ids[0]:nil
        }
    }

    /// Read only the selected TTY of the unique frontmost native window.
    /// Re-read it so a focus switch cannot authorize background input.
    public func keyboardTargetTTY() throws -> String? {
        let front = try object("cwin", form:"test", selector:comparison(["pisf"],.init(boolean:true)))
        let subject = try property("ttty",of:property("tcnt",of:front))
        let before = try strings(send(subject,timeout / 2))
        guard before.count == 1, before[0].hasPrefix("/dev/") else {return nil}
        let after = try strings(send(subject,timeout / 2))
        return before == after ? before[0] : nil
    }

    /// Live input alone can select the exact TTY without a scripting process.
    /// No text, command, key or approval is sent by this preparation.
    public func prepareLiveInput(tty:String,write:(NSAppleEventDescriptor,NSAppleEventDescriptor,TimeInterval)throws->Void) throws -> UInt32? {
        try autoreleasepool {
            let deadline=clock()+timeout
            func budget() throws -> TimeInterval {
                try Task.checkCancellation()
                let remaining=deadline-clock()
                guard remaining>0 else {throw TerminalReadEventError.timedOut}
                return remaining
            }
            func get(_ subject:NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {try send(subject,budget())}
            func set(_ subject:NSAppleEventDescriptor,_ value:NSAppleEventDescriptor) throws {try write(subject,value,budget())}
            let all=NSAppleEventDescriptor(descriptorType:aeCode("abso"),data:NSAppleEventDescriptor(enumCode:aeCode("all ")).data)!
            let tabs=try matching("ttab",property:["ttty"],tty:tty,container:object("cwin",form:"indx",selector:all))
            guard try strings(get(property("ttty",of:tabs)))==[tty] else {return nil}
            try set(property("tbsl",of:tabs),.init(boolean:true))
            let selected=try matching("cwin",property:["tcnt","ttty"],tty:tty)
            let ids=try windowIDs(get(property("ID  ",of:selected)))
            guard ids.count==1 else {return nil}
            let bound=try inputWindows(tty:tty,ready:false,windowID:ids[0])
            try set(property("pmnd",of:bound),.init(boolean:false))
            try set(property("pidx",of:bound),.init(int32:1))
            let verified=try windowIDs(get(property("ID  ",of:inputWindows(tty:tty,ready:true,windowID:ids[0]))))
            return verified==ids ? ids[0]:nil
        }
    }

    package func applyTitle(_ title: String, tty: String,
                    write: (NSAppleEventDescriptor, NSAppleEventDescriptor, TimeInterval) throws -> Void) throws -> String {
        let tab = try matching("ttab", property: ["ttty"], tty: tty, container: allWindows())
        let deadline = clock() + timeout
        func remaining() throws -> TimeInterval {
            guard clock() < deadline else { throw AutomationIPC.Failure.timeout }
            return deadline - clock()
        }
        func read(_ key: String) throws -> NSAppleEventDescriptor { try send(property(key, of: tab), remaining()) }
        guard try strings(read("ttty")) == [tty] else { throw TerminalReadEventError.ambiguous }
        try write(property("titl", of: tab), .init(string: title), remaining())
        try write(property("tdct", of: tab), .init(boolean: true), remaining())
        // Terminal returns one list per window, including empty lists for
        // windows without the target. Require exactly one boolean leaf.
        var displayFlag: Bool?
        func collectFlag(_ descriptor: NSAppleEventDescriptor, depth: Int = 0) throws {
            guard depth < 8, descriptor.numberOfItems <= 4096 else { throw TerminalReadEventError.incompatible }
            if descriptor.descriptorType == typeAEList {
                for index in 0..<descriptor.numberOfItems {
                    guard let item = descriptor.atIndex(index + 1) else { throw TerminalReadEventError.incompatible }
                    try collectFlag(item, depth: depth + 1)
                }
            } else {
                guard displayFlag == nil, [typeBoolean, typeTrue, typeFalse].contains(descriptor.descriptorType) else {
                    throw TerminalReadEventError.incompatible
                }
                displayFlag = descriptor.booleanValue
            }
        }
        try collectFlag(read("tdct"))
        guard displayFlag == true, try strings(read("titl")) == [title], try strings(read("ttty")) == [tty] else {
            throw AppError.message("원래 탭의 제목 표시를 확인하지 못했습니다.")
        }
        return title
    }

    private func allOrdinal() throws -> NSAppleEventDescriptor {
        guard let all = NSAppleEventDescriptor(descriptorType: aeCode("abso"), data: NSAppleEventDescriptor(enumCode: aeCode("all ")).data) else {
            throw TerminalReadEventError.incompatible
        }
        return all
    }

    private func allWindows() throws -> NSAppleEventDescriptor {
        try object("cwin", form: "indx", selector: allOrdinal())
    }

    private func readTitles(_ ttys: [String], in windows: NSAppleEventDescriptor,
                            get: (NSAppleEventDescriptor, RemoteTerminalPerformance.NativeQuery) throws -> NSAppleEventDescriptor) throws -> [String: String] {
        let tabs = try matching("ttab", property: ["ttty"], ttys: ttys, container: windows)
        return try RemoteTerminalPerformance.shared.measure(.terminalMetadata) {
            let before = try get(property("ttty", of: tabs), .bulkBefore)
            let names = try strings(get(property("titl", of: tabs), .bulkTitle))
            let after = try get(property("ttty", of: tabs), .bulkAfter)
            let keys = try strings(before)
            guard before.descriptorType == after.descriptorType, before.data == after.data,
                  keys.count == names.count, Set(keys).count == keys.count, Set(keys).isSubset(of: Set(ttys)) else { return [:] }
            return Dictionary(uniqueKeysWithValues: zip(keys, names))
        }
    }

    func profileTitles(_ ttys: [String]) throws -> [String: String] {
        guard !ttys.isEmpty else { return [:] }
        let deadline = clock() + timeout
        return try readTitles(ttys, in: allWindows()) { subject, _ in
            try Task.checkCancellation()
            let remaining = deadline - clock()
            guard remaining > 0 else { throw TerminalReadEventError.timedOut }
            return try send(subject, remaining)
        }
    }

    public func history(tty:String) throws -> String {
        try autoreleasepool {
            let all=NSAppleEventDescriptor(descriptorType:aeCode("abso"),data:NSAppleEventDescriptor(enumCode:aeCode("all ")).data)!
            let windows=try object("cwin",form:"indx",selector:all)
            let tabs=try matching("ttab",property:["ttty"],tty:tty,container:windows)
            let deadline=clock()+timeout
            func get(_ name:String) throws -> [String] {
                try Task.checkCancellation()
                let remaining=deadline-clock()
                guard remaining>0 else {throw TerminalReadEventError.timedOut}
                return try strings(send(property(name,of:tabs),remaining))
            }
            let before=try get("ttty"),history=try get("hist"),after=try get("ttty")
            guard before==[tty],after==before,history.count==1 else {throw TerminalReadEventError.ambiguous}
            return history[0]
        }
    }

    /// First frames need only contents. Live frames may obtain the selected
    /// window's ID in one exact-TTY event, without a JXA process or a
    /// scan of unrelated titles. The callback independently verifies visibility.
    public func screens(ttys: [String], includeTitles: Bool = true, titleTTYS: [String]? = nil,
                        observed: ((TerminalScreen) -> Void)? = nil,
                        presentation: ((String, UInt32) -> TerminalTextSnapshot?)? = nil) throws -> TerminalSnapshot {
        try autoreleasepool {
            guard !ttys.isEmpty else { return TerminalSnapshot() }
            var seen = Set<String>()
            let targets = ttys.filter { seen.insert($0).inserted }
            var seenTitles = Set<String>()
            let titleTargets = (titleTTYS ?? targets).filter { seen.contains($0) && seenTitles.insert($0).inserted }
            let deadline = clock() + max(0, timeout)
            func recordSlowTitleBatch(_ started: TimeInterval?) {
                guard let started, clock() - started >= Self.slowBatchThreshold else { return }
                slowTitlesBatch()
            }
            func getValue(_ subject: NSAppleEventDescriptor, _ query: RemoteTerminalPerformance.NativeQuery) throws -> NSAppleEventDescriptor {
                try Task.checkCancellation()
                let remaining = deadline - clock()
                guard remaining > 0.02 else { throw TerminalReadEventError.timedOut }
                let isTitlesBatch = query == .bulkBefore || query == .bulkTitle || query == .bulkAfter
                let started = isTitlesBatch ? clock() : nil
                do {
                    let value: NSAppleEventDescriptor
                    if let diagnostics {
                        value = try diagnostics.measureNativeQuery(purpose:purpose,query:query,targets:targets.count,remaining:remaining,
                            reply:{ .init(kind:$0.descriptorType,items:$0.numberOfItems) }) { try send(subject,remaining) }
                    } else { value = try send(subject, remaining) }
                    recordSlowTitleBatch(started)
                    return value
                } catch {
                    recordSlowTitleBatch(started)
                    throw error
                }
            }
            func get(_ subject: NSAppleEventDescriptor, _ query: RemoteTerminalPerformance.NativeQuery) throws -> [String] {
                try strings(getValue(subject,query))
            }
            let windows = try allWindows()
            var result = TerminalSnapshot()
            var titlesByTTY: [String: String] = [:]
            var contentsByTTY: [String: String]?
            var titleReadTimedOut = false
            // An exact TTY predicate is part of its single get event. A stable
            // batch needs three events regardless of size, so it saves events
            // only from four targets onward; keep tiny reads individual.
            if batchContents, targets.count >= 4, targets.count <= 256 {
                do {
                    let started=clock()
                    defer {if clock()-started >= Self.slowContentsThreshold {slowContentsBatch()}}
                    let tabs = try matching("ttab", property: ["ttty"], ttys: targets, container: windows)
                    let values = try RemoteTerminalPerformance.shared.measure(.terminalContents) { () -> [String: String] in
                        let before = try getValue(property("ttty", of: tabs), .bulkContentsBefore)
                        let contents = try get(property("pcnt", of: tabs), .bulkContents)
                        let after = try getValue(property("ttty", of: tabs), .bulkContentsAfter)
                        let selected = try strings(before)
                        guard before.descriptorType == after.descriptorType, before.data == after.data,
                              selected.count == contents.count, Set(selected).count == selected.count,
                              selected.allSatisfy({ seen.contains($0) }) else { return [:] }
                        return Dictionary(uniqueKeysWithValues: zip(selected, contents))
                    }
                    if !values.isEmpty {
                        contentsByTTY = values
                        if let observed {
                            for (tty, contents) in values { observed(TerminalScreen(tty: tty, contents: contents)) }
                        }
                    } else {
                        slowContentsBatch()
                    }
                } catch {
                    let status = (error as NSError).code
                    if [-1743, -1744].contains(status) { throw TerminalAdapterError.permissionDenied }
                    if status == -1712 { throw TerminalReadEventError.timedOut }
                    if error is AutomationIPC.Failure || error is TerminalAdapterError || error is CancellationError { throw error }
                    if case TerminalReadEventError.timedOut = error { throw error }
                    if case TerminalReadEventError.incompatible = error { contentsBatchUnavailable() }
                    else if [-1700, -1708].contains(status) { contentsBatchUnavailable() }
                    else if status != -1728 { throw error }
                }
            }
            // Like screen contents, title matching is encoded in each exact
            // get event. Batch only when four or more stale labels amortize the
            // stable three-event identity check.
            if includeTitles, batchTitles, titleTargets.count >= 4, titleTargets.count <= 256 {
                do {
                    let values = try readTitles(titleTargets, in: windows, get: getValue)
                    if values.count == titleTargets.count && Set(values.keys) == Set(titleTargets) {
                        titlesByTTY = values
                    } else {
                        // Optional labels can fall back to exact reads once;
                        // remember an incompatible batch for this Terminal PID.
                        titleBatchUnavailable()
                    }
                } catch {
                    let status = (error as NSError).code
                    if [-1743, -1744].contains(status) { throw TerminalAdapterError.permissionDenied }
                    // Titles are presentation metadata. A slow title query must
                    // never discard fresh terminal contents or block approvals.
                    if status == -1712 { titleReadTimedOut = true }
                    if error is AutomationIPC.Failure || error is TerminalAdapterError || error is CancellationError { throw error }
                    if case TerminalReadEventError.timedOut = error { titleReadTimedOut = true }
                    if case TerminalReadEventError.incompatible = error { titleBatchUnavailable(); titleReadTimedOut = true }
                    else if [-1700, -1708].contains(status) { titleBatchUnavailable(); titleReadTimedOut = true }
                    else if status != -1728 && status != -1712 && !(error is TerminalReadEventError) { throw error }
                    // Unsupported bulk metadata does not disable the native
                    // exact contents reader or start a second script process.
                }
            }
            for tty in targets {
                do {
                    var tab = try matching("ttab", property: ["ttty"], tty: tty, container: windows)
                    let contents: [String]
                    if let batched = contentsByTTY?[tty] { contents = [batched] }
                    else {
                        contents = try RemoteTerminalPerformance.shared.measure(.terminalContents) {
                            if let id = windowHints[tty], id > 0, let number = Int32(exactly: id) {
                                let window = try object("cwin", form: "ID  ", selector: .init(int32: number))
                                let scoped = try matching("ttab", property: ["ttty"], tty: tty, container: window)
                                do {
                                    let values = try get(property("pcnt", of: scoped), .text)
                                    if !values.isEmpty { tab = scoped; return values }
                                } catch TerminalReadEventError.incompatible {
                                    // Older Terminal implementations may lack this object form.
                                } catch let error as NSError where error.domain == NSOSStatusErrorDomain &&
                                    [-1728, -1700, -1708].contains(error.code) {}
                                // The tab may have moved. Use the same deadline, never a selected tab.
                            }
                            return try get(property("pcnt", of: tab), .text)
                        }
                    }
                    guard contents.count <= 1 else { throw TerminalReadEventError.ambiguous }
                    guard let screen = contents.first else { continue }
                    if contentsByTTY?[tty] == nil { observed?(TerminalScreen(tty: tty, contents: screen)) }
                    var title: String?
                    if includeTitles && !titleReadTimedOut && titleTargets.contains(tty) { do {
                        let titles = try titlesByTTY[tty].map { [$0] } ?? RemoteTerminalPerformance.shared.measure(.terminalMetadata) { try get(property("titl", of: tab),.customTitle) }
                        if titles.count == 1 { title = titles[0].trimmingCharacters(in: .whitespacesAndNewlines) }
                    } catch {
                        // A title may disappear after the screen was read. The
                        // contents still came from this exact TTY, not a neighbour.
                        // Optional metadata failure never invalidates that fresh read.
                        if purpose == .monitor, TerminalAppleEvents.isTransientReadFailure(error) {
                            titleReadTimedOut = true
                        } else {
                            if error is AutomationIPC.Failure || error is TerminalAdapterError || error is CancellationError { throw error }
                            if error is TerminalReadEventError { titleReadTimedOut = true }
                            let status = (error as NSError).code
                            if status == -1712 { titleReadTimedOut = true }
                            if !(error is TerminalReadEventError), ![-1728, -1712].contains(status) { throw error }
                        }
                    } }
                    var output = TerminalScreen(tty: tty, contents: screen, title: title?.isEmpty == false ? title : nil)
                    if let presentation {
                        let selectedWindow = try matching("cwin", property: ["tcnt", "ttty"], tty: tty)
                        let ids = try RemoteTerminalPerformance.shared.measure(.terminalMetadata) { try getValue(property("ID  ", of: selectedWindow),.selectedWindow) }
                        var displays: [(UInt32, TerminalTextSnapshot)] = []
                        for id in Set(try windowIDs(ids)) {
                            try Task.checkCancellation()
                            if let display = presentation(screen, id) { displays.append((id, display)) }
                        }
                        // Native tab groups expose hidden virtual windows too.
                        // Never choose an arbitrary match or infer a cursor.
                        if displays.count == 1 {
                            let confirmed = try RemoteTerminalPerformance.shared.measure(.terminalMetadata) { try windowIDs(getValue(property("ID  ", of: selectedWindow),.selectedConfirm)) }
                            if confirmed.contains(displays[0].0) {
                                output.display = displays[0].1
                                if displays[0].1.screen == screen { output.cursor = displays[0].1.cursor }
                            }
                        }
                    }
                    result.screens.append(output)
                } catch {
                    if error is AutomationIPC.Failure || error is TerminalAdapterError || error is CancellationError { throw error }
                    if case TerminalReadEventError.incompatible = error { throw error }
                    if case TerminalReadEventError.timedOut = error { throw error }
                    let status = (error as NSError).code
                    if status == -1743 { throw TerminalAdapterError.permissionDenied }
                    if [-1700, -1708].contains(status) { throw TerminalReadEventError.incompatible }
                    if status == -1712 { throw TerminalReadEventError.timedOut }
                    result.failures.append(TerminalReadFailure(tty: tty, message: "원본 Terminal 탭을 읽지 못했습니다. (\(status))"))
                }
            }
            if includeTitles, !(purpose == .monitor && titleReadTimedOut), result.screens.contains(where: { titleTargets.contains($0.tty) && $0.title == nil }) {
                do {
                    let before = try getValue(property("ID  ", of: windows),.windowBefore)
                    let selected = try get(property("ttty", of: property("tcnt", of: windows)),.windowSelection)
                    let names = try get(property("pnam", of: windows),.windowName)
                    let after = try getValue(property("ID  ", of: windows),.windowAfter)
                    // Pair names only while the window identity/order is stable.
                    // This is presentation metadata, never an input binding.
                    if before.descriptorType == aeCode("list"), after.descriptorType == aeCode("list"),
                       before.data == after.data, before.numberOfItems == selected.count, selected.count == names.count {
                        for index in result.screens.indices where titleTargets.contains(result.screens[index].tty) && result.screens[index].title == nil {
                            let matches = selected.indices.filter { selected[$0] == result.screens[index].tty }
                            if matches.count == 1 {
                                let name = names[matches[0]].trimmingCharacters(in: .whitespacesAndNewlines)
                                result.screens[index].title = name.isEmpty ? nil : name
                            }
                        }
                    }
                } catch {
                    if purpose == .monitor, TerminalAppleEvents.isTransientReadFailure(error) { return result }
                    let status = (error as NSError).code
                    if [-1743, -1744].contains(status) { throw TerminalAdapterError.permissionDenied }
                    if [-1700, -1708].contains(status) { throw TerminalReadEventError.incompatible }
                    if status == -1712 { throw TerminalReadEventError.timedOut }
                    if error is AutomationIPC.Failure || error is TerminalAdapterError || error is CancellationError || error is TerminalReadEventError { throw error }
                    if status != -1728 { throw error }
                }
            }
            return result
        }
    }
}

/// A tab address can be reused by another CLI within the same Terminal process.
package struct TerminalMonitorTitles {
    private struct Entry { let source: String; let value: String?; let at: TimeInterval }
    private var entries: [String: Entry] = [:]
    private let lifetime: TimeInterval = 300
    package init() {}

    package func plan(ttys: [String], sources: [String: String], fresh: Bool, deferred: Bool,
                      now: TimeInterval) -> (read: Set<String>, cached: [String: String]) {
        var read = Set<String>(), cached: [String: String] = [:]
        for tty in ttys {
            let entry = entries[tty].flatMap { $0.source == sources[tty] ? $0 : nil }
            if fresh || (entry == nil && sources[tty] != nil) || (!deferred && (entry.map { now - $0.at >= lifetime } ?? true)) {
                read.insert(tty)
            } else if let entry, now - entry.at < lifetime {
                cached[tty] = entry.value
            }
        }
        return (read, cached)
    }

    package mutating func record(tty: String, source: String, value: String?, now: TimeInterval) {
        entries[tty] = Entry(source: source, value: value, at: now)
        if entries.count > 512 { entries = entries.filter { now - $0.value.at < lifetime } }
    }

    package mutating func invalidate(tty: String) { entries.removeValue(forKey: tty) }
}

/// One stable native enumeration supplies both routing hints and tab labels.
/// A window's name can describe a different tab in a multi-tab window.
struct TerminalTabDirectory: Sendable {
    let windows: [String: UInt32]
    let titles: [String: String]

    init(_ rows: [TerminalProfileTabSnapshot]) {
        let byWindow = Dictionary(grouping: rows, by: \.windowID)
        let unique = Dictionary(grouping: rows, by: \.tty).compactMapValues { $0.count == 1 ? $0.first : nil }
        windows = unique.mapValues(\.windowID)
        titles = unique.compactMapValues { row in
            let fallback = byWindow[row.windowID]?.count == 1 ? row.windowTitle : nil
            return [row.tabLabel, fallback].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
    }
}

enum TerminalAppleEvents {
    private static let lock = NSLock()
    private static var incompatiblePID: pid_t?
    private static var incompatiblePresentationPID: pid_t?
    private static var incompatibleTitlesPID: pid_t?
    private static var incompatibleContentsPID: pid_t?
    private static var slowContentsBatchPID: pid_t?
    private static var slowContentsBatchUntil: TimeInterval = 0
    private static var slowTitlesBatchPID: pid_t?
    private static var slowTitlesBatchUntil: TimeInterval = 0
    private static var cacheOwner: TerminalProcessIdentity?
    private static var titles = TerminalMonitorTitles()
    private static var routes: (owner: TerminalProcessIdentity, windows: [String: UInt32], until: TimeInterval)?

    /// Yield the Terminal channel after each property so a pending input or
    /// validation never has to wait for the whole directory scan.
    private static func directoryRows(owner: TerminalProcessIdentity, profile: Bool) throws -> [TerminalProfileTabSnapshot] {
        let rows = try TerminalAppleEventReader(timeout: profile ? 5 : 3) { subject, remaining in
            try AutomationIPC.shared.run(host: ScreenHost.terminal.title, readOnly: true,
                budget: min(remaining, profile ? 1 : 0.55), admissionWait: min(remaining, profile ? 0.8 : 0.25),
                tripsBreaker: false, monitor: true) {
                try inputEvent(owner: owner, subject: subject, timeout: remaining, tripsBreaker: false)
            }
        }.positionRows(includeProfile: profile)
        try Task.checkCancellation()
        guard TerminalProcessLookup.identity(pid: owner.pid) == owner else { throw AutomationIPC.Failure.invalidated }
        return rows
    }

    static func profileRows(owner: TerminalProcessIdentity, ttys: [String]) throws -> [TerminalProfileTabSnapshot] {
        do {
            let rows = try directoryRows(owner: owner, profile: true)
            return try TerminalProfileTopology.normalizedRows(rows, ttys: ttys)
        } catch TerminalReadEventError.incompatible {
            return try TerminalProfileTopology.readRows(ttys, timeout: 5)
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && [-1700, -1708, -1728].contains(error.code) {
            return try TerminalProfileTopology.readRows(ttys, timeout: 5)
        }
    }

    static func monitorDirectory() throws -> TerminalTabDirectory {
        let owner = try TerminalProcessLookup.automation.resolve()
        let directory = try TerminalTabDirectory(directoryRows(owner: owner, profile: false))
        lock.withLock { routes = (owner, directory.windows, ProcessInfo.processInfo.systemUptime + 30) }
        return directory
    }

    static func profileWindowMetadata(tty:String,owner suppliedOwner:TerminalProcessIdentity? = nil, admissionWait:TimeInterval = 0) throws -> TerminalWindowMetadata? {
        let owner=try suppliedOwner ?? TerminalProcessLookup.running()
        guard TerminalProcessLookup.identity(pid:owner.pid)==owner else {return nil}
        let reader=TerminalAppleEventReader(timeout:3) {try inputEvent(owner:owner,subject:$0,timeout:$1)}
        guard let windowID=try AutomationIPC.shared.run(host:"Terminal",readOnly:true,budget:3,admissionWait:admissionWait,body:{try reader.selectedWindow(tty:tty)}) else {return nil}
        return try inputMetadata(tty:tty,windowID:windowID,owner:owner)
    }

    static func applyTitle(_ title: String, tty: String) throws -> String {
        let owner = try TerminalProcessLookup.running()
        let reader = TerminalAppleEventReader(timeout: 5) { try inputEvent(owner: owner, subject: $0, timeout: $1) }
        defer { lock.withLock { titles.invalidate(tty: tty) } }
        return try reader.applyTitle(title, tty: tty) { subject, value, timeout in
            _ = try inputEvent(owner: owner, subject: subject, value: value, timeout: timeout)
        }
    }

    static func profileTitles(_ ttys: [String]) throws -> [String: String] {
        let owner = try TerminalProcessLookup.running()
        return try TerminalAppleEventReader(timeout: 2) { try inputEvent(owner: owner, subject: $0, timeout: $1) }.profileTitles(ttys)
    }

    static func keyboardTargetTTY(gate: AutomationIPC = .shared,
                                  read: @escaping () throws -> String? = readKeyboardTarget) throws -> String? {
        // Keep both focus observations in one read slot. An input worker already
        // holding this host reuses its flight and its remaining deadline.
        return try gate.run(host: ScreenHost.terminal.title, readOnly: true, budget: 1,
                            admissionWait: 0.5, tripsBreaker: false, body: read)
    }

    private static func readKeyboardTarget() throws -> String? {
        let owner = try TerminalProcessLookup.running()
        return try TerminalAppleEventReader(timeout: 1) {
            try inputEvent(owner: owner, subject: $0, timeout: $1, tripsBreaker: false)
        }.keyboardTargetTTY()
    }
    static func prepareLiveInput(tty:String,owner suppliedOwner:TerminalProcessIdentity? = nil) throws -> TerminalWindowMetadata? {
        let owner=try suppliedOwner ?? TerminalProcessLookup.running()
        let reader=TerminalAppleEventReader(timeout:3) {try inputEvent(owner:owner,subject:$0,timeout:$1)}
        guard let windowID=try reader.prepareLiveInput(tty:tty,write:{subject,value,timeout in
            _ = try inputEvent(owner:owner,subject:subject,value:value,timeout:timeout)
        }) else {return nil}
        return try inputMetadata(tty:tty,windowID:windowID,owner:owner)
    }

    private static func send(_ event:NSAppleEventDescriptor, owner:TerminalProcessIdentity, timeout:TimeInterval, readOnly:Bool,
                             purpose: RemoteTerminalPerformance.NativePurpose = .other, tripsBreaker: Bool = true) throws -> NSAppleEventDescriptor {
        // The monitor passes the remaining time for the entire scan to each event.
        // Cutting it short here can open the whole host circuit while Terminal is replying.
        let budget = min(timeout, readOnly && purpose == .monitor ? 5 : 2)
        guard budget > 0 else { throw AutomationIPC.Failure.timeout }
        return try AutomationIPC.shared.run(host:ScreenHost.terminal.title,readOnly:readOnly,budget:budget,tripsBreaker:tripsBreaker) {
            guard TerminalProcessLookup.identity(pid:owner.pid) == owner else { throw AutomationIPC.Failure.invalidated }
            let noConsent = NSAppleEventDescriptor.SendOptions(rawValue:UInt(kAEDoNotPromptForUserConsent))
            let remaining = try AutomationIPC.shared.remainingBudget(upTo: budget)
            let reply = try event.sendEvent(options:[.waitForReply,.neverInteract,noConsent],timeout:remaining)
            guard TerminalProcessLookup.identity(pid:owner.pid) == owner else { throw AutomationIPC.Failure.invalidated }
            let status = reply.paramDescriptor(forKeyword:aeCode("errn"))?.int32Value ?? 0
            if [-1743,-1744].contains(status) { throw TerminalAdapterError.permissionDenied }
            if status == -1712 { throw NSError(domain:NSOSStatusErrorDomain,code:Int(status)) }
            return reply
        }
    }
    private static func inputEvent(owner:TerminalProcessIdentity,subject:NSAppleEventDescriptor,value:NSAppleEventDescriptor?=nil,timeout:TimeInterval,tripsBreaker:Bool = true) throws -> NSAppleEventDescriptor {
        guard TerminalProcessLookup.identity(pid:owner.pid)==owner else {throw TerminalReadEventError.ambiguous}
        let event=NSAppleEventDescriptor(eventClass:aeCode("core"),eventID:aeCode(value == nil ? "getd":"setd"),targetDescriptor:.init(processIdentifier:owner.pid),returnID:-1,transactionID:0)
        event.setParam(subject,forKeyword:aeCode("----"))
        if let value {event.setParam(value,forKeyword:aeCode("data"))}
        let reply:NSAppleEventDescriptor
        do {reply=try send(event,owner:owner,timeout:timeout,readOnly:value == nil,tripsBreaker:tripsBreaker)}
        catch {
            if [-1743,-1744].contains((error as NSError).code) {throw TerminalAdapterError.permissionDenied}
            throw error
        }
        let status=reply.paramDescriptor(forKeyword:aeCode("errn"))?.int32Value ?? 0
        if [-1743,-1744].contains(status) {throw TerminalAdapterError.permissionDenied}
        guard status==0 else {throw NSError(domain:NSOSStatusErrorDomain,code:Int(status))}
        guard TerminalProcessLookup.identity(pid:owner.pid)==owner else {throw TerminalReadEventError.ambiguous}
        if value != nil {return .null()}
        guard let result=reply.paramDescriptor(forKeyword:aeCode("----")) else {throw TerminalReadEventError.incompatible}
        return result
    }

    private static func inputMetadata(tty:String,windowID:UInt32,owner:TerminalProcessIdentity) throws -> TerminalWindowMetadata? {
        guard TerminalProcessLookup.identity(pid:owner.pid)==owner else {return nil}
        return TerminalAdapter.windowMetadata(tty: tty, windowID: windowID, selected: true, minimized: false,
                                              host: .terminal, expectedOwnerPID: owner.pid)
    }

    static func isTransientReadFailure(_ error: Error) -> Bool {
        if case AutomationIPC.Failure.timeout = error { return true }
        if case AutomationIPC.Failure.open = error { return true }
        if case TerminalReadEventError.timedOut = error { return true }
        return (error as NSError).code == -1712
    }

    static func screens(ttys: [String], includeTitles: Bool = true, includeCursor: Bool = false,
                        purpose: RemoteTerminalPerformance.NativePurpose = .other, freshTitles: Bool = false,
                        deferTitles: Bool = false, titleSources: [String: String] = [:], observed: ((TerminalScreen) -> Void)? = nil,
                        fallback: ((Set<String>) throws -> TerminalSnapshot)? = nil) throws -> TerminalSnapshot? {
        let owner = try TerminalProcessLookup.automation.resolve()
        guard !ttys.isEmpty else { return TerminalSnapshot() }
        let pid = owner.pid
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if cacheOwner != owner {
            cacheOwner = owner; titles = TerminalMonitorTitles()
            incompatiblePID = nil; incompatiblePresentationPID = nil; incompatibleContentsPID = nil; incompatibleTitlesPID = nil
            slowContentsBatchPID = nil; slowContentsBatchUntil = 0
            slowTitlesBatchPID = nil; slowTitlesBatchUntil = 0
        }
        let unsupported = incompatiblePID == pid || (includeCursor && incompatiblePresentationPID == pid)
        // Explicit identity checks can also batch fresh titles. Both sides
        // of the batch validate the TTY vector independently of cached labels.
        let batchTitles = incompatibleTitlesPID != pid && purpose != .monitor
        let slowContentsFallback = slowContentsBatchPID == pid && now < slowContentsBatchUntil
        let slowTitlesFallback = slowTitlesBatchPID == pid && now < slowTitlesBatchUntil
        let suppressTitleReads = !freshTitles && (deferTitles || slowContentsFallback || slowTitlesFallback)
        let batchContents = incompatibleContentsPID != pid && !slowContentsFallback
        let hints = routes.flatMap { $0.owner == owner && now < $0.until ? $0.windows : nil } ?? [:]
        let plan = titles.plan(ttys: includeTitles ? ttys : [], sources: titleSources, fresh: freshTitles, deferred: suppressTitleReads, now: now)
        lock.unlock()
        func withTitles(_ input: TerminalSnapshot) -> TerminalSnapshot {
            guard includeTitles else { return input }
            var snapshot = input
            let recordedAt = ProcessInfo.processInfo.systemUptime
            lock.withLock {
                for index in snapshot.screens.indices {
                    let tty = snapshot.screens[index].tty
                    if plan.read.contains(tty), let source = titleSources[tty], cacheOwner == owner {
                        titles.record(tty: tty, source: source, value: snapshot.screens[index].title, now: recordedAt)
                    } else if snapshot.screens[index].title == nil {
                        snapshot.screens[index].title = plan.cached[tty]
                    }
                }
            }
            return snapshot
        }
        if unsupported { return try fallback.map { try withTitles($0(plan.read)) } }
        var reader = TerminalAppleEventReader(timeout:5,batchTitles: batchTitles, titleBatchUnavailable: {
            lock.lock(); incompatibleTitlesPID = pid; lock.unlock()
        }, batchContents: batchContents, contentsBatchUnavailable: {
            lock.lock(); incompatibleContentsPID = pid; lock.unlock()
        }, slowContentsBatch: {
            lock.lock()
            slowContentsBatchPID = pid
            slowContentsBatchUntil = ProcessInfo.processInfo.systemUptime + 3
            lock.unlock()
        }, slowTitlesBatch: {
            lock.lock()
            slowTitlesBatchPID = pid
            slowTitlesBatchUntil = ProcessInfo.processInfo.systemUptime + 60
            lock.unlock()
        }, diagnostics: .shared, purpose: purpose) { subject, timeout in
            let event = NSAppleEventDescriptor(eventClass: aeCode("core"), eventID: aeCode("getd"),
                targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid), returnID: -1, transactionID: 0)
            event.setParam(subject, forKeyword: aeCode("----"))
            let reply: NSAppleEventDescriptor
            do { reply = try send(event,owner:owner,timeout:timeout,readOnly:true,purpose:purpose) }
            catch {
                if [-1743, -1744].contains((error as NSError).code) { throw TerminalAdapterError.permissionDenied }
                throw error
            }
            let status = reply.paramDescriptor(forKeyword: aeCode("errn"))?.int32Value ?? 0
            if [-1743, -1744].contains(status) { throw TerminalAdapterError.permissionDenied }
            guard status == 0 else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            guard let value = reply.paramDescriptor(forKeyword: aeCode("----")) else { throw TerminalReadEventError.incompatible }
            return value
        }
        reader.windowHints = hints
        do {
            return try withTitles(reader.screens(ttys: ttys, includeTitles: !plan.read.isEmpty,
                titleTTYS: Array(plan.read), observed: observed,
                presentation: includeCursor ? { TerminalCursorReader.snapshot(screen: $0, windowID: $1) } : nil))
        }
        catch TerminalReadEventError.incompatible {
            lock.withLock {
                if includeCursor { incompatiblePresentationPID = pid } else { incompatiblePID = pid }
            }
            return try fallback.map { try withTitles($0(plan.read)) }
        }
        catch TerminalReadEventError.timedOut { throw AutomationIPC.Failure.timeout }
    }
    static func readPermission() throws -> Bool {
        guard let access = try HostAutomationPermission.status(.terminal,eventClass:aeCode("core"),eventID:aeCode("getd"),cacheOnly:false) else { throw AutomationIPC.Failure.busy }
        if access == errAEEventNotPermitted || access == errAEEventWouldRequireUserConsent { return false }
        guard access == noErr else { throw AppError.message("Terminal 자동화 상태를 확인하지 못했습니다. (\(access))") }
        return true
    }
    static func history(tty:String) throws -> String {
        let owner = try TerminalProcessLookup.automation.resolve()
        let pid = owner.pid
        let reader=TerminalAppleEventReader(timeout:5) {subject,timeout in
            let event=NSAppleEventDescriptor(eventClass:aeCode("core"),eventID:aeCode("getd"),targetDescriptor:.init(processIdentifier:pid),returnID:-1,transactionID:0)
            event.setParam(subject,forKeyword:aeCode("----"))
            let reply=try send(event,owner:owner,timeout:timeout,readOnly:true)
            let status=reply.paramDescriptor(forKeyword:aeCode("errn"))?.int32Value ?? 0
            if [-1743,-1744].contains(status) {throw TerminalAdapterError.permissionDenied}
            guard status==0 else {throw NSError(domain:NSOSStatusErrorDomain,code:Int(status))}
            guard let value=reply.paramDescriptor(forKeyword:aeCode("----")) else {throw TerminalReadEventError.incompatible}
            return value
        }
        return try reader.history(tty:tty)
    }
}

extension TerminalAppleEventReader {
    private func listItems(_ list: NSAppleEventDescriptor, limit: Int) throws -> [NSAppleEventDescriptor] {
        guard list.descriptorType == aeCode("list"), list.numberOfItems <= limit else { throw TerminalReadEventError.incompatible }
        return try (0..<list.numberOfItems).map { index in
            guard let value = list.atIndex(index + 1) else { throw TerminalReadEventError.incompatible }
            return value
        }
    }

    /// Keep window and tab arrays nested until the complete address map has been rechecked.
    /// Non-document Terminal windows can have a missing ID and no scriptable tabs.
    package func positionRows(includeTitles: Bool = true, includeProfile: Bool = false) throws -> [TerminalProfileTabSnapshot] {
        let deadline = clock() + timeout
        let windows = try allWindows()
        let tabs = try object("ttab", form: "indx", selector: allOrdinal(), container: windows)
        func get(_ name: String, of subject: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
            try Task.checkCancellation()
            let remaining = deadline - clock()
            guard remaining > 0 else { throw TerminalReadEventError.timedOut }
            return try send(property(name, of: subject), remaining)
        }
        let ids = try get("ID  ", of: windows)
        let addresses = try get("ttty", of: tabs)
        let windowIDs = try listItems(ids, limit: 512)
        let tabGroups = try listItems(addresses, limit: 512)
        let titleGroups = includeTitles ? try listItems(get("titl", of: tabs), limit: 512) : []
        let names = includeTitles ? try listItems(get("pnam", of: windows), limit: 512) : []
        let selected = includeProfile ? try listItems(get("ttty", of: property("tcnt", of: windows)), limit: 512) : []
        let settings = includeProfile ? try listItems(get("pnam", of: property("tcst", of: tabs)), limit: 512) : []
        func isMissing(_ item: NSAppleEventDescriptor) -> Bool {
            item.descriptorType == aeCode("null") || (item.descriptorType == aeCode("type") && item.typeCodeValue == aeCode("msng"))
        }
        let validWindowCount = windowIDs.filter { !isMissing($0) }.count
        if includeProfile {
            guard includeTitles, [windowIDs.count, validWindowCount].contains(selected.count),
                  [windowIDs.count, validWindowCount].contains(settings.count) else { throw TerminalReadEventError.incompatible }
        }
        guard [windowIDs.count, validWindowCount].contains(tabGroups.count),
              !includeTitles || (tabGroups.count == titleGroups.count && [windowIDs.count, validWindowCount].contains(names.count)) else {
            throw TerminalReadEventError.ambiguous
        }
        var rows: [TerminalProfileTabSnapshot] = [], seenWindows = Set<UInt32>()
        for (i, raw) in windowIDs.enumerated() where !isMissing(raw) {
            guard raw.descriptorType == aeCode("long"), raw.int32Value > 0 else { throw TerminalReadEventError.incompatible }
            let id = UInt32(raw.int32Value), order = seenWindows.count
            guard seenWindows.insert(id).inserted else { throw TerminalReadEventError.ambiguous }
            let groupIndex = tabGroups.count == windowIDs.count ? i : order
            let ttys = try strings(tabGroups[groupIndex])
            let titles = includeTitles ? try listItems(titleGroups[groupIndex], limit: 4096) : []
            guard !includeTitles || titles.count == ttys.count else { throw TerminalReadEventError.ambiguous }
            let active = includeProfile ? selected[selected.count == windowIDs.count ? i : order].stringValue : nil
            let profiles = includeProfile ? try strings(settings[settings.count == windowIDs.count ? i : order]) : []
            if includeProfile {
                guard profiles.count == ttys.count, ttys.isEmpty || active.map(ttys.contains) == true else {
                    throw TerminalReadEventError.incompatible
                }
            }
            for (tabOrder, tty) in ttys.enumerated() {
                guard tty.hasPrefix("/dev/") else { throw TerminalReadEventError.incompatible }
                var row = TerminalProfileTabSnapshot(tty: tty, windowID: id, windowOrder: order, tabOrder: tabOrder)
                if includeTitles {
                    let name = names[names.count == windowIDs.count ? i : order]
                    row.windowTitle = isMissing(name) ? nil : name.stringValue
                    let title = titles[tabOrder]
                    if !isMissing(title), let value = title.stringValue, !value.isEmpty { row.tabLabel = value }
                }
                if includeProfile {
                    row.selectedTTY = active
                    row.selected = tty == active
                    row.settingsName = profiles[tabOrder]
                    row.customTitle = row.tabLabel
                }
                rows.append(row)
            }
        }
        guard try get("ID  ", of: windows).data == ids.data,
              try get("ttty", of: tabs).data == addresses.data else { throw TerminalReadEventError.ambiguous }
        return rows
    }

    package func windowSelection(tty: String) throws -> (id: UInt32, selected: Bool, minimized: Bool)? {
        // The common case is one predicate on the selected, visible tab. Hidden
        // tabs still resolve to their owner window and report an inactive state.
        if let id = try selectedWindow(tty: tty) { return (id, true, false) }
        let candidates = try positionRows(includeTitles: false).filter { $0.tty == tty }
        guard candidates.count == 1, let row = candidates.first else { return nil }
        let window = try object("cwin", form: "ID  ", selector: .init(int32: Int32(row.windowID)))
        let tab = try matching("ttab", property: ["ttty"], tty: tty, container: window)
        let minimized = try send(property("pmnd", of: window), timeout)
        guard [aeCode("bool"),aeCode("true"),aeCode("fals")].contains(minimized.descriptorType) else { throw TerminalReadEventError.incompatible }
        let selected = try strings(send(property("ttty", of: property("tcnt", of: window)), timeout)) == [tty]
        guard try strings(send(property("ttty", of: tab), timeout)) == [tty] else { return nil }
        if selected && !minimized.booleanValue { return try selectedWindow(tty: tty).map { ($0, true, false) } }
        return (row.windowID, selected, minimized.booleanValue)
    }
}

extension TerminalAppleEvents {
    static func windowMetadata(tty: String) throws -> TerminalWindowMetadata? {
        let owner = try TerminalProcessLookup.running()
        let selection = try AutomationIPC.shared.run(host: "Terminal", readOnly: true, budget: 3, admissionWait: 1.5) {
            try TerminalAppleEventReader(timeout: 3) { try inputEvent(owner: owner, subject: $0, timeout: $1) }.windowSelection(tty: tty)
        }
        guard let selection else { return nil }
        return TerminalAdapter.windowMetadata(tty: tty, windowID: selection.id, selected: selection.selected,
                                              minimized: selection.minimized, host: .terminal, expectedOwnerPID: owner.pid)
    }

    static func confirmsCapture(_ expected: TerminalWindowMetadata) throws -> Bool {
        guard expected.ownerBundleID == ScreenHost.terminal.bundleID,
              let owner = TerminalProcessLookup.identity(pid: expected.ownerPID) else { return false }
        let id = try AutomationIPC.shared.run(host: "Terminal", readOnly: true, budget: 2, admissionWait: 1.5) {
            try TerminalAppleEventReader(timeout: 2) { try inputEvent(owner: owner, subject: $0, timeout: $1) }.selectedWindow(tty: expected.tty)
        }
        guard id == expected.windowID else { return false }
        return TerminalAdapter.windowMetadata(tty: expected.tty, windowID: expected.windowID, selected: true, minimized: false,
                                              host: .terminal, expectedOwnerPID: owner.pid) == expected
    }

    static func positionRows(owner: TerminalProcessIdentity) throws -> [TerminalProfileTabSnapshot] {
        try AutomationIPC.shared.run(host: "Terminal", readOnly: true, budget: 5, admissionWait: 1.5) {
            try TerminalAppleEventReader(timeout: 5) { try inputEvent(owner: owner, subject: $0, timeout: $1) }.positionRows()
        }
    }
}

extension TerminalAppleEventReader {
    /// Every property is scoped to the selected, non-minimized window containing the exact TTY.
    /// A concurrent tab switch makes the predicate empty instead of reading the new selection.
    package func keyboardPreparation(tty: String, windowID: UInt32, agent: AgentKind, expected: String?,
                                     goalWorkingComparison: Bool) throws -> TerminalDelivery {
        let window = try inputWindows(tty: tty, ready: true, windowID: windowID)
        let tab = try property("tcnt", of: window)
        let end = clock() + timeout
        func read(_ name: String) throws -> [String] {
            try Task.checkCancellation()
            let remaining = end - clock()
            guard remaining > 0 else { throw AutomationIPC.Failure.timeout }
            return try strings(send(property(name, of: tab), remaining))
        }
        guard try read("ttty") == [tty] else { return .missingTarget }
        guard try read("prcs").contains(where: { $0.lowercased().contains(agent.rawValue) }) else { return .agentMissing }
        if let expected {
            let rows = try read("pcnt")
            guard rows.count == 1 else { return .missingTarget }
            func normalize(_ value: String) -> String {
                let text = value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                return goalWorkingComparison ? CodexProgressScreen.normalizedWorkingScreen(text) : text
            }
            guard normalize(rows[0]) == normalize(expected) else { return .screenChanged }
        }
        return try read("ttty") == [tty] ? .sent : .missingTarget
    }
}

extension TerminalAppleEvents {
    static func prepareKeyboardInput(tty: String, window: TerminalWindowMetadata, agent: AgentKind,
                                     expected: String?, goalWorkingComparison: Bool) throws -> TerminalDelivery {
        guard let owner = TerminalProcessLookup.identity(pid: window.ownerPID) else { return .missingTarget }
        return try AutomationIPC.shared.runInput(host: "Terminal", budget: 3, admissionWait: 2) {
            let reader = TerminalAppleEventReader(timeout: 3) { try inputEvent(owner: owner, subject: $0, timeout: $1) }
            return try reader.keyboardPreparation(tty: tty, windowID: window.windowID, agent: agent,
                                                  expected: expected, goalWorkingComparison: goalWorkingComparison)
        }
    }
}
