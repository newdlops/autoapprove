import Foundation
import TerminalInputSupport

/// Absolute tab label, separate from command input and terminal text colors.
public struct TerminalTabLabel: Codable, Equatable, Sendable {
    public static let titleLimit = 80
    public var title: String
    public var color: String?
    public init(title: String, color: String? = nil) { self.title = title; self.color = color }
    public static let markers = ["red":"🔴", "orange":"🟠", "yellow":"🟡", "green":"🟢", "blue":"🔵", "purple":"🟣", "gray":"⚪️"]
    public static func baseTitle(_ title:String) -> String {
        var result=title
        while let prefix=markers.values.map({$0+" "}).first(where:{result.hasPrefix($0)}) {result.removeFirst(prefix.count)}
        return result
    }
    public func validated() throws -> Self {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw AppError.message("탭 제목을 입력해주세요.") }
        guard title.count <= Self.titleLimit else { throw AppError.message("탭 제목은 \(Self.titleLimit)자까지 입력할 수 있습니다.") }
        guard !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) else {
            throw AppError.message("탭 제목은 제어 문자 없이 한 줄로 입력해주세요.")
        }
        guard color.map({ Self.markers[$0] != nil }) ?? true else {
            throw AppError.message("색상은 red·orange·yellow·green·blue·purple·gray 또는 default를 사용해주세요.")
        }
        return .init(title: title, color: color)
    }
    public var rendered: String {
        if let color, let marker = Self.markers[color] { return marker + " " + title }
        return title
    }
}

extension AgentSession {
    public var canRenameTerminalTab: Bool {
        phase != .ended && (terminal == .terminal || terminal == .iterm) && tty.hasPrefix("/dev/") && pid > 0
    }

    public var editableTabTitle: String { TerminalTabLabel.baseTitle(terminalTitle ?? "") }

    /// Keep any existing native marker independent of AutoApprove's display color.
    func editedTabLabel(_ title: String) throws -> TerminalTabLabel {
        let marker = TerminalTabLabel.markers.first { terminalTitle?.hasPrefix($0.value + " ") == true }
        let value = try TerminalTabLabel(title: title).validated()
        return try TerminalTabLabel(title: marker == nil ? value.title : TerminalTabLabel.baseTitle(value.title),
                                    color: marker?.key).validated()
    }
}

public enum TerminalTabLabelAdapter {
    public static func apply(host: ScreenHost, target: ScreenTarget, label: TerminalTabLabel) throws -> String {
        let label = try label.validated()
        guard [.terminal, .iterm].contains(host), target.tty.hasPrefix("/dev/") else {
            throw AppError.message("탭 이름을 변경할 원래 터미널 연결을 확인해주세요.")
        }
        let identity: TTYInputIdentity?
        if let pid = target.sourcePID {
            let process = try TTYInputIdentity.capture(pid: pid)
            guard target.jobPIDs.contains(pid), process.processStart == target.sourceStarted,
                  NativeTerminalDevice.matches(target.tty, device: dev_t(bitPattern: process.device)) else {
                throw AppError.message("원래 프로세스와 탭의 연결이 바뀌었습니다.")
            }
            identity = process
        } else { identity = nil }
        // Slot admission can outlive the requesting process. A kernel identity check
        // here catches TTY reuse without running process discovery inside the slot.
        return try AutomationIPC.shared.run(host: host.title, readOnly: false, budget: 8, admissionWait: 2.5) {
            if let identity {
                let current = try TTYInputIdentity.capture(pid: identity.pid)
                guard current.sameProcess(as: identity), current.processGroup == current.foregroundGroup else {
                    throw AppError.message("원래 프로세스와 탭의 연결이 바뀌었습니다.")
                }
            }
            if host == .terminal { return try TerminalAppleEvents.applyTitle(label.rendered, tty: target.tty) }
            let output = try AutomationScript.run(script(host: host, tty: target.tty, label: label),
                                                  app: host.title, denied: .automationDenied(host.title), admissionWait: 2.5)
            guard let result = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? JSONObject,
                  result["tty"] as? String == target.tty, result["title"] as? String == label.rendered else {
                throw AppError.message("원래 탭에 적용된 이름을 확인하지 못했습니다.")
            }
            return label.rendered
        }
    }
    public static func script(host: ScreenHost, tty: String, label: TerminalTabLabel) throws -> String {
        guard [.terminal, .iterm].contains(host), tty.hasPrefix("/dev/"), !tty.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AppError.message("탭 이름·색상 표식 변경은 Terminal과 iTerm2에서 지원합니다.")
        }
        let label = try label.validated()
        let target = try AutomationScript.literal(["tty": tty, "title": label.rendered])
        let lookup = host == .terminal
            ? "for (const window of app.windows()) for (const tab of skipClosed(() => window.tabs()) || []) if (skipClosed(() => tab.tty()) === target.tty) { found = tab; break; }"
            : "for (const window of app.windows()) for (const tab of skipClosed(() => window.tabs()) || []) for (const session of skipClosed(() => tab.sessions()) || []) if (skipClosed(() => session.tty()) === target.tty) { found = session; foundTab = tab; break; }"
        let property = host == .terminal ? "customTitle" : "name"
        return """
        (() => {
          const app = Application('\(host == .terminal ? "com.apple.Terminal" : "com.googlecode.iterm2")'), target = \(target);
          if (!app.running()) throw Error('터미널 앱이 실행 중이 아닙니다.');
          function skipClosed(read) { try { return read(); } catch(error) { if ([-1743,-1744].includes(Number(error.errorNumber || error.number))) throw error; return null; } }
          let found = null, foundTab = null;
          \(lookup)
          if (!found || found.tty() !== target.tty) throw Error('원래 터미널 탭을 찾지 못했습니다.');
          \(host == .terminal ? "found.customTitle(); found.titleDisplaysCustomTitle();" : "found.name(); foundTab.title();")
          found.\(property) = target.title;
          \(host == .terminal ? "found.titleDisplaysCustomTitle = true; if (found.titleDisplaysCustomTitle() !== true) throw Error('탭의 사용자 지정 제목 표시를 확인하지 못했습니다.');" : "foundTab.title = target.title; if (String(foundTab.title()) !== target.title) throw Error('탭 제목 적용 결과가 다릅니다.');")
          if (found.tty() !== target.tty || String(found.\(property)()) !== target.title) throw Error('탭 이름 적용 결과가 다릅니다.');
          return JSON.stringify({tty:target.tty,title:String(found.\(property)())});
        })();
        """
    }
}
