import Foundation
import os

actor CodexProfileLaunchBatch {
    struct Location: Sendable {
        let tty: String
        let windowID: UInt32
        var requiredDirectory: String? = nil
        var owner: TerminalProcessIdentity? = nil
    }

    @TaskLocal static var current: CodexProfileLaunchBatch?
    private var verified: [String: (CodexNativePeerIdentity, CodexProfileLaunchRuntime)] = [:]

    // Actor methods can interleave at await. Only one restore may prepare a shared daemon at a time.
    private var runtimeWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    private func acquireRuntime(_ home: String) async {
        if runtimeWaiters[home] == nil { runtimeWaiters[home] = []; return }
        await withCheckedContinuation { runtimeWaiters[home, default: []].append($0) }
    }

    private func releaseRuntime(_ home: String) {
        if runtimeWaiters[home]?.isEmpty == false { runtimeWaiters[home]?.removeFirst().resume() }
        else { runtimeWaiters.removeValue(forKey: home) }
    }

    private var initialSlots: TerminalProfileSlots?
    nonisolated let reservedLocations = OSAllocatedUnfairLock(initialState: [UUID: Location]())
    nonisolated let openedTabs = OSAllocatedUnfairLock(initialState: [UUID: Location]())

    nonisolated let pendingTabs = OSAllocatedUnfairLock(initialState: [UUID: TerminalProfileTabOpener.Pending]())

    private let savedEntries: [UUID?: [TerminalProfileEntry]]

    private let pendingCounts: [UUID?: Int]

    init(entries: [TerminalProfileEntry] = [], pendingEntries: [TerminalProfileEntry] = []) {
        pendingCounts = Dictionary(grouping: pendingEntries.filter { $0.host == .terminal }, by: { $0.terminalTab?.window }).mapValues(\.count)
        savedEntries = Dictionary(grouping: entries.filter { $0.terminalTab != nil }, by: { $0.terminalTab?.window })
    }

    func destination(_ layout: TerminalProfileTabLayout, anchor: String?) throws -> (tty: String?, anchor: String?, windowID: UInt32?, requiredDirectory: String?) {
        let entries = savedEntries[layout.window] ?? []
        var directories: [Int: String] = [:]
        for entry in entries {
            if let tab = entry.terminalTab { directories[tab.tabOrder] = entry.cwd }
        }
        return try terminalSlots().destination(layout, anchor: anchor, savedDirectories: directories, siblings: entries.compactMap(\.terminalTab))
    }

    func pendingCount(for entry: TerminalProfileEntry) -> Int {
        pendingCounts[entry.terminalTab?.window] ?? 0
    }

    func verifyTerminalOwner() throws {
        guard let owner = initialSlots?.owner else { return }
        guard TerminalProcessLookup.identity(pid: owner.pid) == owner else { throw TerminalProfileAccessError.terminalNotRunning }
    }

    func reusableLocation(for entryID: UUID, inventory: () throws -> TerminalProfileSlots = { try TerminalProfileSlots.read() }) throws -> Location? {
        guard let cached = openedTabs.withLock({ $0[entryID] }) else { return nil }
        let current = try inventory()
        if (cached.owner == nil || cached.owner == current.owner),
           current.windows.contains(where: { $0.id == cached.windowID && $0.ttys.contains(cached.tty) }) { return cached }
        _ = openedTabs.withLock { $0.removeValue(forKey: entryID) }
        discardInitialSlots()
        return nil
    }

    func discardInitialSlots() { initialSlots = nil }

    private func terminalSlots() throws -> TerminalProfileSlots {
        if let initialSlots { return initialSlots }
        let snapshot = try TerminalProfileSlots.read(layouts: savedEntries.values.flatMap { $0.compactMap(\.terminalTab) })
        initialSlots = snapshot
        return snapshot
    }

    func runtime(for entry: TerminalProfileEntry,
                 peer: @Sendable (String) throws -> CodexNativePeerIdentity? = { try CodexCohortRuntime.peer(home: $0) },
                 attest: @Sendable (String) throws -> CodexNativePeerIdentity = { try CodexOfficialExecutable.verifyServer(CodexQueueConnection(home: $0)) },
                 prepare: @Sendable () async throws -> CodexProfileLaunchRuntime) async throws -> CodexProfileLaunchRuntime {
        let home = try CodexAccountTransitionTarget.canonicalHome(entry.providerHome ?? NSHomeDirectory() + "/.codex")
        await acquireRuntime(home)
        defer { releaseRuntime(home) }
        try Task.checkCancellation()
        let before = try? peer(home)
        if let before, let (expected, runtime) = verified[home], expected == before {
            return runtime
        }
        verified.removeValue(forKey: home)
        let runtime = try await prepare()
        if !runtime.standalone, let before, (try? attest(home)) == before {
            verified[home] = (before, runtime)
        }
        return runtime
    }
}
