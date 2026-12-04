import Foundation

/// The last monitor to stop releases the single process activity. Idle system sleep stays available.
@MainActor package final class MonitoringActivity {
    package enum Source: String, CaseIterable { case screen, hookListener, claudeHooks, hookWait, managedServer, codexApprovals, osPermissions, groupDelivery, mailbox }
    private var sources: Set<Source> = []
    package private(set) var token: NSObjectProtocol?
    private var running = false

    package var diagnostics: JSONObject {
        ["running": running, "assertionActive": token != nil, "sources": sources.map(\.rawValue).sorted()]
    }

    package init() {}

    package func start() {
        running = true
        refresh()
    }

    package func set(_ source: Source, active: Bool) {
        if active { guard sources.insert(source).inserted else { return } }
        else { guard sources.remove(source) != nil else { return } }
        refresh()
    }

    func stop() {
        running = false
        refresh()
    }

    private func refresh() {
        if running && !sources.isEmpty {
            if token == nil {
                token = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                    reason: "터미널, 승인 요청 및 그룹 메시지 감시")
            }
        } else if let token {
            ProcessInfo.processInfo.endActivity(token)
            self.token = nil
        }
    }
}
