// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// The hours shown by the Google Calendar card: a window of today from the
/// current hour, with today's events in it laid out in columns.
struct SitePreviewCalendarLayout {
    struct Block: Identifiable {
        let event: GoogleCalendarEvent
        let start: Date
        let end: Date
        let column: Int

        var id: String { event.id }
    }

    let windowStart: Date
    let hours: Int
    let blocks: [Block]
    let columns: Int

    var windowEnd: Date { windowStart.addingTimeInterval(TimeInterval(hours) * 3600) }

    /// Shorter events are drawn this long so their titles fit.
    private static let minimumDuration: TimeInterval = 30 * 60

    init(events: [GoogleCalendarEvent], now: Date, hours: Int = 6, calendar: Calendar = .current) {
        let day = calendar.startOfDay(for: now)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        let timed = events.compactMap { event -> (GoogleCalendarEvent, Date, Date)? in
            guard let start = SitePreviewDate.parse(event.start),
                  let end = SitePreviewDate.parse(event.end), end > start,
                  start < dayEnd, end > now else { return nil }
            return (event, start, end)
        }.sorted { $0.1 < $1.1 }

        self.hours = hours
        let startHour = min(calendar.component(.hour, from: now), 24 - hours)
        windowStart = calendar.date(byAdding: .hour, value: startHour, to: day) ?? day
        let windowEnd = windowStart.addingTimeInterval(TimeInterval(hours) * 3600)

        var columnEnds: [Date] = []
        var blocks: [Block] = []
        for (event, start, end) in timed where start < windowEnd && end > windowStart {
            let blockStart = max(start, windowStart)
            let blockEnd = min(max(end, blockStart + Self.minimumDuration), windowEnd)
            let column = columnEnds.firstIndex { $0 <= blockStart } ?? columnEnds.count
            if column == columnEnds.count {
                columnEnds.append(blockEnd)
            } else {
                columnEnds[column] = blockEnd
            }
            blocks.append(Block(event: event, start: blockStart, end: blockEnd, column: column))
        }
        self.blocks = blocks
        columns = max(columnEnds.count, 1)
    }
}

/// Hour lines, event blocks and a current-time line, like a day view.
struct SitePreviewCalendarTimeline: View {
    let layout: SitePreviewCalendarLayout
    let now: Date
    let onOpen: (URL) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    private static let hourHeight: CGFloat = 36
    private static let minimumLabelWidth: CGFloat = 52
    private static let labelLeading: CGFloat = 12
    private static let labelTrailing: CGFloat = 8
    private static let labelFontSize: CGFloat = 11
    private static let verticalInset: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            let labels = hourLabels
            let labelWidth = labelColumnWidth(labels)
            let eventsWidth = proxy.size.width - labelWidth - 8
            ZStack(alignment: .topLeading) {
                ForEach(labels.indices, id: \.self) { index in
                    hourRow(index, label: labels[index])
                }
                ForEach(layout.blocks) { block in
                    eventBlock(block, width: eventsWidth, labelWidth: labelWidth)
                }
                if now >= layout.windowStart && now <= layout.windowEnd {
                    nowLine(width: proxy.size.width, labelWidth: labelWidth)
                }
            }
            .padding(.vertical, Self.verticalInset)
        }
        .frame(height: CGFloat(layout.hours) * Self.hourHeight + Self.verticalInset * 2)
    }

    private func y(_ date: Date) -> CGFloat {
        CGFloat(date.timeIntervalSince(layout.windowStart) / 3600) * Self.hourHeight
    }

    /// Formatted once so the column is measured from the strings it shows.
    private var hourLabels: [String] {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour()
        return (0..<layout.hours).map { index in
            layout.windowStart.addingTimeInterval(TimeInterval(index) * 3600).formatted(style)
        }
    }

    /// Wide enough for the longest hour label, which varies by locale, e.g.
    /// Chinese 12-hour labels are wider than English ones.
    private func labelColumnWidth(_ labels: [String]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: Self.labelFontSize)
        let widest = labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return max(Self.minimumLabelWidth, ceil(Self.labelLeading + widest + Self.labelTrailing))
    }

    private func hourRow(_ index: Int, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)
            Text(verbatim: label)
                .font(.system(size: Self.labelFontSize))
                .foregroundStyle(.secondary)
                .padding(.leading, Self.labelLeading)
        }
        .offset(y: CGFloat(index) * Self.hourHeight)
    }

    private func eventBlock(
        _ block: SitePreviewCalendarLayout.Block,
        width: CGFloat,
        labelWidth: CGFloat
    ) -> some View {
        let columnWidth = width / CGFloat(layout.columns)
        let height = y(block.end) - y(block.start) - 2
        let color = block.event.color.map { Color(nsColor: NSColor(hexString: $0)) } ?? .accentColor
        return SitePreviewCalendarEventButton(
            event: block.event,
            color: color,
            showsTime: height >= 32,
            onOpen: onOpen
        )
        .frame(width: columnWidth - 2, height: height)
        .offset(x: labelWidth + CGFloat(block.column) * columnWidth, y: y(block.start) + 1)
    }

    private func nowLine(width: CGFloat, labelWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Circle().frame(width: 8, height: 8)
            Rectangle().frame(height: 2)
        }
        .foregroundStyle(Color.accentColor)
        .frame(width: width - labelWidth + 4)
        .offset(x: labelWidth - 4, y: y(now) - 4)
    }
}

private struct SitePreviewCalendarEventButton: View {
    let event: GoogleCalendarEvent
    let color: Color
    let showsTime: Bool
    let onOpen: (URL) -> Void
    @State private var isHovered = false

    var body: some View {
        Button {
            onOpen(event.url)
        } label: {
            HStack(spacing: 0) {
                Rectangle().fill(color).frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(event.title.isEmpty ? Strings.noTitle : event.title)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    if showsTime, let start = SitePreviewDate.parse(event.start),
                       let end = SitePreviewDate.parse(event.end) {
                        Text(start..<end, format: .interval.hour().minute())
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                Spacer(minLength: 0)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(color.opacity(isHovered ? 0.32 : 0.2))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private enum Strings {
        static let noTitle = NSLocalizedString(
            "sitePreview.calendar.noTitle", value: "(No title)",
            comment: "Site preview hover card - Google Calendar event without a title")
    }
}
