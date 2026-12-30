import Foundation

/// A status card is accepted only after this app requested a fresh /status.
/// No account text or terminal contents are persisted in the reservation.
public struct CodexStatusIdentity: Codable {
    /// The brand header also remains above ordinary conversation history.
    /// Only a standalone welcome pane can signal a conversation reset; an
    /// answer, tool result or previous user message makes it historical.
    static func isWelcomeReset(_ screen: String) -> Bool {
        guard CodexProgressScreen.ready(screen), cards(screen).isEmpty else { return false }
        let rows = PromptDetector.normalizedLines(screen).map {
            $0.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "│┃"))
                .trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty && !$0.allSatisfy { "─━╌╭╮╰╯┌┐└┘ ".contains($0) } }
        guard rows.first?.hasPrefix(">_ OpenAI Codex (v") == true,
              rows.filter({ $0.hasPrefix(">_ OpenAI Codex (v") }).count == 1,
              rows.filter({ $0.hasPrefix("›") || $0.hasPrefix("»") }).count == 1,
              let composer = rows.firstIndex(where: { $0.hasPrefix("›") || $0.hasPrefix("»") }) else { return false }
        // ready() already validates the complete composer/footer, including
        // model status bars and percent-left hints. Do not narrow that grammar.
        var tip = false
        for line in rows[1..<composer] {
            if line.hasPrefix("Tip:") { tip = true; continue }
            // A tip may wrap, but chat/tool markers never belong to it.
            if line.hasPrefix("•") || line.hasPrefix("●") || line.hasPrefix("◦") ||
                line.hasPrefix("›") || line.hasPrefix("»") || line.contains("```") { return false }
            if tip { continue }
            if line == "~" || line.hasPrefix("/") || line.hasPrefix("~/") || line.hasPrefix("…/") ||
                line.hasPrefix("model:") || line.hasPrefix("directory:") { continue }
            return false
        }
        return true
    }

    /// /status is available while a Codex task runs. Only the composer and
    /// modal/input conflicts matter; generic idle-only recovery rules do not.
    public static func canQuery(_ screen:String)->Bool {
        let phase=ActivityDetector.detect(screen,agent:.codex).phase
        return [.idle,.working].contains(phase) && CodexProgressScreen.emptyComposer(screen) &&
            !RemoteMessageReadiness.hasMenu(screen,agent:.codex)
    }
    /// The status footer must be the last visible row, outside ordinary scrollback.
    enum ModalPage: Equatable { case overview, session(UUID?), other }
    static func modalPage(_ screen: String) -> ModalPage? {
        let rows = PromptDetector.normalizedLines(screen).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let footer = rows.last, footer.contains("↑/↓/j/k"),
              (footer.hasPrefix("←/→ tabs") && footer.hasSuffix("esc close") ||
               footer.hasPrefix("←→ ") && footer.hasSuffix(" esc")),
              let header = rows.lastIndex(where: { $0.hasPrefix(">_ Session status") }),
              rows[header].split(whereSeparator: \.isWhitespace).dropLast() == [">_", "Session", "status"],
              rows[header].split(whereSeparator: \.isWhitespace).last?.first == "v" else { return nil }
        let body = rows[(header + 1)...].dropLast()
        guard let tabs = body.first?.split(whereSeparator: \.isWhitespace),
              tabs == ["Overview", "Configuration", "Session"] || tabs == ["‹", "Configuration", "Session"] ||
              tabs == ["Overview", "Configuration", "›"] else { return nil }
        let fields = body.dropFirst().map { $0.hasPrefix("› ") ? String($0.dropFirst(2)) : $0 }
        let ids = fields.indices.filter { fields[$0].hasPrefix("Session:") }
        // A fresh remote conversation has no token usage yet. Codex can show
        // just Server, Model and a per-window limit on its Overview page.
        if ids.isEmpty, fields.contains(where: { $0.hasPrefix("Model:") }),
           tabs.last == "›" || fields.contains(where: {
               $0.hasPrefix("Server:") || $0.hasPrefix("Token usage:") || $0.hasPrefix("Limits:") ||
               $0.split(separator: ":", maxSplits: 1).first?.hasSuffix(" limit") == true && $0.contains(":")
           }) { return .overview }
        guard ids.count == 1, let index = ids.first else { return .other }
        var value = String(fields[index].dropFirst("Session:".count)).trimmingCharacters(in: .whitespaces)
        for continuation in fields.dropFirst(index + 1) {
            guard value.count < 36, continuation.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { break }
            value += continuation
        }
        return .session(value.count == 36 ? UUID(uuidString: value) : nil)
    }
    package static func visibleModalSessionID(_ screen: String) -> UUID? {
        guard case .session(let id) = modalPage(screen) else { return nil }
        return id
    }
    /// Only consider the tail after the last exact /pwd reply. A card already
    /// above that reply can be scrolled into view again without a new /status.
    enum DirectoryBoundary: Equatable { case absent, ready, card(String) }
    static func directoryBoundary(_ screen: String, cwd: String) -> DirectoryBoundary {
        let rows = PromptDetector.normalizedLines(screen).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let marker = rows.lastIndex(of: "• Current working directory: " + cwd),
              let composer = rows.lastIndex(where: { $0.hasPrefix("›") || $0.hasPrefix("»") }),
              composer > marker else { return .absent }
        let tail = rows[(marker + 1)..<composer].filter { !$0.isEmpty }
        func border(_ row: String) -> Bool { row.allSatisfy { "─━╌│┃╭╮╰╯┌┐└┘ ".contains($0) } }
        if tail.allSatisfy(border) { return .ready }
        let body = tail.drop(while: { border($0) || ["› /status", "» /status", "/status"].contains($0) })
        guard let header = body.first, header.trimmingCharacters(in: CharacterSet(charactersIn: "│┃ ")).hasPrefix(">_ OpenAI Codex (v"),
              !body.contains(where: { $0.hasPrefix("›") || $0.hasPrefix("»") || $0.hasPrefix("•") }) else { return .absent }
        let ids = cards(body.joined(separator: "\n"))
        guard ids.count == 1, let (id, count) = ids.first, count == 1 else { return .absent }
        return .card(id)
    }
    /// Cross-check the launch UUID only against the last status pane still on
    /// screen. A later answer, slash command, welcome pane or scrollback card
    /// cannot establish which conversation is displayed now.
    package static func showsResumedThread(_ id: UUID, screen: String) -> Bool {
        let rows = PromptDetector.normalizedLines(screen).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " │┃\t"))
        }.filter { !$0.isEmpty }
        guard let header = rows.lastIndex(where: { $0.hasPrefix(">_ OpenAI Codex (v") }),
              let composer = rows.lastIndex(where: { $0.hasPrefix("›") || $0.hasPrefix("»") }),
              header < composer, canQuery(screen) else { return false }
        let pane = rows[header..<composer]
        guard !pane.contains(where: { ["›", "»", "•", "◦", "●"].contains(String($0.prefix(1))) }),
              let sessionLine = pane.lastIndex(where: { $0.hasPrefix("Session:") }),
              cards(pane.joined(separator: "\n")) == [id.uuidString.lowercased(): 1] else { return false }
        let afterID = pane.suffix(from: pane.index(after: sessionLine))
        return afterID.allSatisfy { row in
            row.hasPrefix("Context window:") || (row.split(separator: ":").first?.hasSuffix("limit") == true && row.contains(":")) ||
                row.allSatisfy { "─━╌╰╯└┘".contains($0) } ||
                (row.count < 36 && row.allSatisfy { $0.isHexDigit || $0 == "-" })
        }
    }

    public var counts:[String:Int]
    public var requested:Date
    public var threadID:String?
    public var fingerprint:String?
    public init(screen:String) {counts=Self.cards(screen);requested=Date()}
    public static func cards(_ screen:String)->[String:Int] {
        var result:[String:Int]=[:]
        let lines=screen.components(separatedBy:.newlines).map{$0.trimmingCharacters(in:.whitespaces).trimmingCharacters(in:CharacterSet(charactersIn:"│┃╭╮╰╯" )).trimmingCharacters(in:.whitespaces)}
        var card:[String]=[]
        func accept() {
            guard card.contains(where:{$0.hasPrefix("Model:")}),card.contains(where:{$0.hasPrefix("Directory:")}),card.contains(where:{$0.hasPrefix("Permissions:")}),card.contains(where:{$0.hasPrefix("Agents.md:")}) else{return}
            var ids:[String]=[]
            for (i,line) in card.enumerated() where line.hasPrefix("Session:") {
                var id=String(line.dropFirst("Session:".count)).trimmingCharacters(in:.whitespaces)
                var next=i+1
                while id.count<36,next<card.count,!card[next].isEmpty,card[next].allSatisfy({$0.isHexDigit || $0=="-"}) {id+=card[next];next+=1}
                if id.count==36,UUID(uuidString:id) != nil {ids.append(id.lowercased())}
            }
            if ids.count==1 {result[ids[0],default:0]+=1}
        }
        for line in lines {
            if line.hasPrefix(">_ OpenAI Codex (v") {accept();card=[line]}
            else if !card.isEmpty {
                if line.hasPrefix("›") || line.hasPrefix("»") {accept();card=[]}
                else {card.append(line)}
            }
        }
        accept();return result
    }
    public func freshThread(in screen:String)->String? {
        freshThread(in: Self.cards(screen))
    }
    public func freshThread(in now:[String:Int])->String? {
        let fresh=now.keys.filter{now[$0,default:0]>counts[$0,default:0]}
        return fresh.count==1 ? fresh[0]:nil
    }
    public mutating func identify(_ screen:String)->Bool {
        guard let thread=freshThread(in:screen) else{return false}
        threadID=thread;fingerprint=PromptDetector.fingerprint(screen);return true
    }
    public func matches(_ screen:String,thread:String)->Bool {
        threadID==thread && fingerprint==PromptDetector.fingerprint(screen)
    }
}
