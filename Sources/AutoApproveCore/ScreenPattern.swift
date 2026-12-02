import Foundation

extension NSRegularExpression {
    func matchesScreenText(_ text: String) -> Bool {
        rangeOfFirstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)).location != NSNotFound
    }

    func screenRange(in text: String) -> Range<String.Index>? {
        Range(rangeOfFirstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)), in: text)
    }

    func replacingMatches(in text: String, with replacement: String) -> String {
        stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: replacement)
    }
}
