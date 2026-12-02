import Foundation

/// Calendar-aligned periods used by usage, activity, and the overview charts.
public struct UsagePeriod: Equatable, Sendable {
    public enum Span: String, Sendable {
        case day, week, month, all
    }

    public let span: Span
    public let offset: Int

    public init?(key: String) {
        switch key {
        case "prevWeek": (span, offset) = (.week, 1)
        case "lastMonth": (span, offset) = (.month, 1)
        default:
            let parts = key.split(separator: "@", omittingEmptySubsequences: false)
            guard let name = parts.first, let span = Span(rawValue: String(name)) else { return nil }
            if parts.count == 1 {
                (self.span, offset) = (span, 0)
                return
            }
            guard parts.count == 2, span != .all, let offset = Int(parts[1]),
                  offset > 0, offset < Int.max / 7 else { return nil }
            (self.span, self.offset) = (span, offset)
        }
    }

    public var previousKey: String? {
        guard span != .all, offset < Int.max / 7 - 1 else { return nil }
        let previous = offset + 1
        if previous == 1, span == .week { return "prevWeek" }
        if previous == 1, span == .month { return "lastMonth" }
        return "\(span.rawValue)@\(previous)"
    }

    /// The calendar days shown in the UI. The upper bound is exclusive.
    public func calendarBounds(now: Date, calendar: Calendar) -> Range<Date>? {
        let today = calendar.startOfDay(for: now)
        let start: Date?
        let end: Date?
        switch span {
        case .day, .week:
            let days = span == .week ? 7 : 1
            start = calendar.date(byAdding: .day, value: 1 - days * (offset + 1), to: today)
            end = calendar.date(byAdding: .day, value: 1 - days * offset, to: today)
        case .month:
            guard let currentStart = calendar.dateInterval(of: .month, for: today)?.start else { return nil }
            start = calendar.date(byAdding: .month, value: -offset, to: currentStart)
            end = offset == 0 ? calendar.date(byAdding: .day, value: 1, to: today)
                : calendar.date(byAdding: .month, value: 1 - offset, to: currentStart)
        case .all:
            return nil
        }
        guard let start, let end else { return nil }
        let firstDay = calendar.startOfDay(for: start)
        let nextDay = calendar.startOfDay(for: end)
        let maximumInterval = Double(Int64.max / 1000)
        guard firstDay < nextDay,
              abs(firstDay.timeIntervalSince1970) < maximumInterval,
              abs(nextDay.timeIntervalSince1970) < maximumInterval else { return nil }
        return firstDay..<nextDay
    }
}
