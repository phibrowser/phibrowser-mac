// Copyright 2026 Phinomenon Inc.
import SwiftUI

struct HistoryCalendarPicker: View {
    @State private var draft: HistoryCalendarSelection
    @FocusState private var focusedDay: Date?
    @State private var hoveredDay: Date?
    let apply: (HistoryCalendarSelection) -> Void
    let clear: () -> Void
    let cancel: () -> Void
    let dateLabel: String

    init(filter: HistoryFilter, dateLabel: String, apply: @escaping (HistoryCalendarSelection) -> Void,
         clear: @escaping () -> Void, cancel: @escaping () -> Void) {
        _draft = State(initialValue: HistoryCalendarSelection(filter: filter))
        self.dateLabel = dateLabel; self.apply = apply; self.clear = clear; self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(verbatim: dateLabel).font(.headline).lineLimit(1)
                Spacer()
                Picker(NSLocalizedString("history.calendar.modePicker", value: "Selection mode", comment: "History - Calendar picker control choosing one day or a date range"), selection: Binding(get: { draft.mode }, set: { draft.setMode($0) })) {
                    ForEach(HistoryCalendarSelection.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            HStack(spacing: 4) {
                Spacer()
                Button { draft.moveMonth(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel(NSLocalizedString("history.calendar.previousMonth", value: "Previous month", comment: "History - Calendar button showing the previous month"))
                    .help(NSLocalizedString("history.calendar.previousMonth", value: "Previous month", comment: "History - Calendar button showing the previous month"))
                Button(NSLocalizedString("history.calendar.today", value: "Today", comment: "History - Calendar button jumping to today")) {
                    let today = draft.calendar.startOfDay(for: Date())
                    draft.showToday(); focusedDay = today
                }
                .help(NSLocalizedString("history.calendar.todayHelp", value: "Show today", comment: "History - Tooltip of the calendar Today button"))
                Button { draft.moveMonth(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel(NSLocalizedString("history.calendar.nextMonth", value: "Next month", comment: "History - Calendar button showing the next month"))
                    .help(NSLocalizedString("history.calendar.nextMonth", value: "Next month", comment: "History - Calendar button showing the next month"))
            }
            HStack(alignment: .top, spacing: 20) {
                month(draft.month)
                if draft.mode == .range {
                    Divider()
                    month(draft.secondMonth)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(NSLocalizedString("history.calendar.clearDates", value: "Clear dates", comment: "History - Calendar button removing the date filter")) { clear() }
                Spacer()
                Button(NSLocalizedString("history.calendar.cancelButton", value: "Cancel", comment: "History - Calendar button closing without changing dates")) { cancel() }.keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("history.calendar.applyDates", value: "Apply dates", comment: "History - Calendar button applying the chosen dates")) { apply(draft) }.buttonStyle(.borderedProminent).disabled(draft.awaitingEnd)
            }
        }.padding(20).frame(width: draft.mode == .range ? 600 : 340)
            .accessibilityIdentifier("nativeHistory.calendar")
    }

    private func month(_ date: Date) -> some View {
        VStack(spacing: 10) {
            Text(verbatim: draft.label(date, monthOnly: true)).font(.headline).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 2) {
                ForEach(Array(draft.weekdaySymbols.enumerated()), id: \.offset) { _, label in
                    Text(verbatim: label).font(.caption).foregroundStyle(.secondary).frame(height: 22).accessibilityHidden(true)
                }
                ForEach(Array(draft.cells(in: date).enumerated()), id: \.offset) { _, day in
                    if let day { dayButton(day) }
                    else { Color.clear.frame(height: 33).accessibilityHidden(true) }
                }
            }
        }.frame(maxWidth: .infinity)
    }

    private func dayButton(_ day: Date) -> some View {
        let selected = draft.contains(day)
        let endpoint = day == draft.start || day == draft.end
        let today = draft.calendar.isDateInToday(day)
        let hovered = hoveredDay == day
        let fill: Color = endpoint ? .accentColor
            : selected ? Color.accentColor.opacity(hovered ? 0.28 : 0.16)
            : hovered ? Color.primary.opacity(0.08) : .clear
        return Button {
            draft.choose(day); focusedDay = day
        } label: {
            Text(verbatim: "\(draft.calendar.component(.day, from: day))")
                .font(.body.weight(endpoint ? .semibold : .regular))
                .frame(maxWidth: .infinity).frame(height: 33)
                .foregroundStyle(endpoint ? Color.white : Color.primary)
                .background(fill, in: RoundedRectangle(cornerRadius: selected && !endpoint ? 0 : 7))
                .overlay { if today { RoundedRectangle(cornerRadius: 7).stroke(Color.accentColor, lineWidth: 1) } }
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .onHover { inside in
                if inside { hoveredDay = day } else if hoveredDay == day { hoveredDay = nil }
            }
            .focused($focusedDay, equals: day)
            .accessibilityLabel(draft.label(day))
            .accessibilityValue(endpoint
                ? (day == draft.start ? NSLocalizedString("history.calendar.startDate", value: "Start date", comment: "History - Accessibility value of the first day of the chosen range") : NSLocalizedString("history.calendar.endDate", value: "End date", comment: "History - Accessibility value of the last day of the chosen range"))
                : selected ? NSLocalizedString("history.calendar.inRange", value: "In selected range", comment: "History - Accessibility value of a day inside the chosen range") : NSLocalizedString("history.calendar.notSelected", value: "Not selected", comment: "History - Accessibility value of a day outside the chosen range"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onKeyPress(.leftArrow) { moveFocus(from: day, days: -1); return .handled }
            .onKeyPress(.rightArrow) { moveFocus(from: day, days: 1); return .handled }
            .onKeyPress(.upArrow) { moveFocus(from: day, days: -7); return .handled }
            .onKeyPress(.downArrow) { moveFocus(from: day, days: 7); return .handled }
    }
    private func moveFocus(from day: Date, days: Int) {
        guard let next = draft.calendar.date(byAdding: .day, value: days, to: day) else { return }
        draft.reveal(next)
        focusedDay = next
    }
}
