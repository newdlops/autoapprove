import AppKit
import Carbon

/// One-based positions within a terminal application. Split panes share a tab.
public struct TerminalListPosition: Codable, Comparable, Sendable {
    public let window: Int
    public let tab: Int

    public init(window: Int, tab: Int) {
        self.window = window
        self.tab = tab
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.window, lhs.tab) < (rhs.window, rhs.tab)
    }

    public static func read(_ host: TerminalKind) throws -> [String: Self] {
        switch host {
        case .terminal:
            guard AXIsProcessTrusted(), try TerminalAppleEvents.readPermission() else { return [:] }
            let owner = try TerminalProcessLookup.running()
            let reader = try TerminalNativeTabReader.terminal(owner: owner)
            let rows = try TerminalProfileTopology.normalizedRows(TerminalAppleEvents.positionRows(owner: owner), ttys: nil)
            let layout = try reader.layoutWindows()
            let hidden = rows.contains { layout.groups[$0.windowID] == nil && !layout.standalone.contains($0.windowID) }
            let labels = hidden ? try reader.tabLabels(in: layout) : [:]
            return positions(rows, layout: layout, labels: labels)
        case .iterm:
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: ScreenHost.iterm.bundleID).first,
                  try HostAutomationPermission.status(.iterm, application: app, eventClass: typeWildCard,
                                                      eventID: typeWildCard, cacheOnly: false) == noErr else { return [:] }
            let script = """
            (() => {
              const app = \(ITermAdapter.app), positions = {};
              if (app.running()) app.windows().forEach((window, w) => {
                window.tabs().forEach((tab, t) => {
                  for (const tty of tab.sessions.tty()) positions[tty] = {window:w+1, tab:t+1};
                });
              });
              return JSON.stringify(positions);
            })();
            """
            let text = try AutomationScript.run(script, app: "iTerm2", denied: .automationDenied("iTerm2"),
                                                timeout: 5, readOnly: true)
            return try JSONDecoder().decode([String: Self].self, from: Data(text.utf8))
        default:
            return [:]
        }
    }

    static func positions(_ rows: [TerminalProfileTabSnapshot], layout: TerminalNativeTabReader.LayoutWindows,
                          labels: [Int: String]) -> [String: Self] {
        let titles = TerminalProfileTabTitles(labels)
        let visible = Set(layout.groups.keys).union(layout.standalone)
        let windowIDs = rows.sorted { $0.windowOrder < $1.windowOrder }.map(\.windowID)
        var numbers: [UInt32: Int] = [:]
        for id in windowIDs where visible.contains(id) && numbers[id] == nil { numbers[id] = numbers.count + 1 }
        var hiddenTabs: [Int: Self] = [:]
        for (id, group) in layout.groups {
            guard let window = numbers[id] else { continue }
            for (index, token) in group.tabs.enumerated() where token != group.selected {
                hiddenTabs[token] = Self(window: window, tab: index + 1)
            }
        }
        var positions: [String: Self] = [:]
        var hiddenMatches: [Int: [String]] = [:]
        let ttyCounts = rows.reduce(into: [String: Int]()) { $0[$1.tty, default: 0] += 1 }
        for row in rows where ttyCounts[row.tty] == 1 {
            if let window = numbers[row.windowID] {
                var tab = row.tabOrder
                if let group = layout.groups[row.windowID], group.tabs.count > 1 {
                    guard let index = group.tabs.firstIndex(of: group.selected) else { continue }
                    tab = index
                }
                positions[row.tty] = Self(window: window, tab: tab + 1)
            } else if let token = titles.match(row) {
                hiddenMatches[token, default: []].append(row.tty)
            }
        }
        for (token, matches) in hiddenMatches where matches.count == 1 { positions[matches[0]] = hiddenTabs[token] }
        return positions
    }
}
