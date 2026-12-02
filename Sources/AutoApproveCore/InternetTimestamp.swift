import Foundation

/// Keeps the existing Foundation wire format for dates with or without milliseconds.
final class InternetTimestamp {
    static let shared = InternetTimestamp()
    private let lock = NSLock()
    private let whole = ISO8601DateFormatter()
    private let fractional = ISO8601DateFormatter()

    private init() {
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func string(from date: Date) -> String {
        lock.withLock { whole.string(from: date) }
    }

    func date(from text: String) -> Date? {
        lock.withLock { fractional.date(from: text) ?? whole.date(from: text) }
    }
}
