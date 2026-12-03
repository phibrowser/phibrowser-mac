// Copyright 2026 Phinomenon Inc.
import Foundation

/// Calendar-local draft. Applying changes the date filter only; cancelling writes nothing.
struct HistoryCalendarSelection {
    enum Mode: String, CaseIterable {
        case single = "Single day", range = "Date range"

        var title: String {
            switch self {
            case .single: NSLocalizedString("history.calendar.mode.single", value: "Single day", comment: "History - Calendar mode choosing one day")
            case .range: NSLocalizedString("history.calendar.mode.range", value: "Date range", comment: "History - Calendar mode choosing a date range")
            }
        }
    }
    let calendar: Calendar
    private(set) var mode: Mode
    private(set) var start: Date
    private(set) var end: Date
    private(set) var awaitingEnd = false
    var month: Date

    init(filter: HistoryFilter, now: Date = Date(), calendar: Calendar = .current) {
        self.calendar = calendar
        let today = calendar.startOfDay(for: now)
        var start = today
        var end = today
        switch filter.range {
        case .custom:
            start = calendar.startOfDay(for: filter.start)
            end = calendar.startOfDay(for: filter.end)
        case .yesterday:
            start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
            end = start
        case .week: start = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        case .all, .today: break
        }
        self.start = min(start, end)
        self.end = max(start, end)
        mode = start == end ? .single : .range
        month = calendar.dateInterval(of: .month, for: min(start, end))?.start ?? today
    }

    var secondMonth: Date { calendar.date(byAdding: .month, value: 1, to: month) ?? month }
    var visibleMonthCount: Int { mode == .range ? 2 : 1 }
    var dayCount: Int { (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1 }
    var weekdaySymbols: [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let offset = calendar.firstWeekday - 1
        return Array(symbols[offset...] + symbols[..<offset])
    }

    mutating func setMode(_ value: Mode) {
        mode = value; awaitingEnd = false
        if value == .single { end = start; reveal(start) }
    }
    mutating func choose(_ date: Date) {
        let day = calendar.startOfDay(for: date)
        if mode == .single { start = day; end = day; awaitingEnd = false }
        else if awaitingEnd { end = max(start, day); start = min(start, day); awaitingEnd = false }
        else { start = day; end = day; awaitingEnd = true }
    }
    mutating func moveMonth(_ delta: Int) {
        if let next = calendar.date(byAdding: .month, value: delta, to: month) { month = next }
    }
    /// Range mode puts the current month on the right, since history has no future dates.
    mutating func showToday(now: Date = Date()) {
        let current = calendar.dateInterval(of: .month, for: now)?.start ?? month
        month = calendar.date(byAdding: .month, value: 1 - visibleMonthCount, to: current) ?? current
    }
    mutating func reveal(_ date: Date) {
        guard let visibleEnd = calendar.date(byAdding: .month, value: visibleMonthCount, to: month) else { return }
        if date < month || date >= visibleEnd {
            month = calendar.dateInterval(of: .month, for: date)?.start ?? month
        }
    }
    func contains(_ date: Date) -> Bool {
        let day = calendar.startOfDay(for: date)
        return day >= start && day <= end
    }
    func cells(in month: Date) -> [Date?] {
        guard let beginning = calendar.dateInterval(of: .month, for: month)?.start,
              let days = calendar.range(of: .day, in: .month, for: beginning) else { return [] }
        let offset = (calendar.component(.weekday, from: beginning) - calendar.firstWeekday + 7) % 7
        var result = Array<Date?>(repeating: nil, count: offset)
        result += days.map { calendar.date(byAdding: .day, value: $0 - 1, to: beginning) }
        result += Array<Date?>(repeating: nil, count: max(0, 42 - result.count))
        return result
    }
    func applying(to filter: HistoryFilter) -> HistoryFilter {
        var result = filter
        result.range = .custom; result.start = start; result.end = end
        return result
    }
    func label(_ date: Date, monthOnly: Bool = false) -> String {
        if monthOnly {
            return date.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.wide).year())
        }
        return date.formatted(Date.FormatStyle(date: .complete, time: .omitted, calendar: calendar, timeZone: calendar.timeZone))
    }
}
