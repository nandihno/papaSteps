import Foundation

/// Calendar-based cutoff for completed walk retention.
struct WalkRetentionPolicy {
    static let retainedMonths = 5

    let calendar: Calendar

    init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    func cutoff(at date: Date) -> Date? {
        calendar.date(byAdding: .month, value: -Self.retainedMonths, to: date)
    }
}
