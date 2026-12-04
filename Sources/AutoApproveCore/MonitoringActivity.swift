import Foundation

/// One activity covers the engine lifetime, including discovery before a session attaches.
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
        if active { sources.insert(source) } else { sources.remove(source) }
    }

    package func stop() {
        running = false
        refresh()
    }

    package static let options: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep, .latencyCritical]

    private func refresh() {
        if running {
            if token == nil {
                token = ProcessInfo.processInfo.beginActivity(options: Self.options,
                    reason: "터미널, 승인 요청 및 그룹 메시지 감시")
            }
        } else if let token {
            ProcessInfo.processInfo.endActivity(token)
            self.token = nil
        }
    }
}
