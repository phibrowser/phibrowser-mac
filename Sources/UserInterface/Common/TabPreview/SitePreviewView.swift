// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// The service part of a pinned tab or bookmark hover card: unread Gmail,
/// recent Notion pages, open Linear issues, upcoming Google Calendar events.
/// Rows are clickable.
struct SitePreviewView: View {
    @ObservedObject var store: SitePreviewStore
    let key: SitePreviewStore.Key
    let onOpen: (URL) -> Void

    /// Rows across the whole card, shared by its lists so several accounts
    /// still fit on screen.
    private static let rowBudget = 10
    private static let maxRowsPerList = 5

    var body: some View {
        let entry = store.entries[key]
        VStack(alignment: .leading, spacing: 0) {
            if let preview = entry?.preview {
                content(for: preview)
            } else if entry?.failed == true {
                SitePreviewNote(text: Strings.loadFailed)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
        }
    }

    @ViewBuilder
    private func content(for preview: SitePreview) -> some View {
        switch preview.status {
        case .signedOut(let signInURL):
            SitePreviewLinkRow(title: Strings.signIn, url: signInURL, onOpen: onOpen)
        case .error:
            SitePreviewNote(text: Strings.loadFailed)
        case .ok:
            switch preview {
            case .gmail(let gmail):
                let rows = Self.rowsPerList(lists: gmail.accounts.count)
                ForEach(gmail.accounts, id: \.account.key) { gmailSection($0, rows: rows) }
            case .notion(let notion):
                let rows = Self.rowsPerList(lists: notion.workspaces.count)
                ForEach(notion.workspaces, id: \.workspace.id) { notionSection($0, rows: rows) }
            case .linear(let linear):
                let lists = linear.workspaces.reduce(0) {
                    $0 + ($1.assigned == nil ? 0 : 1) + ($1.created == nil ? 0 : 1)
                }
                let rows = Self.rowsPerList(lists: lists)
                ForEach(linear.workspaces, id: \.organization.id) { linearSection($0, rows: rows) }
            case .googleCalendar(let calendar):
                ForEach(calendar.accounts, id: \.account.key) { calendarSection($0) }
            }
        }
    }

    private static func rowsPerList(lists: Int) -> Int {
        min(maxRowsPerList, max(2, rowBudget / max(lists, 1)))
    }

    // MARK: Gmail

    private func gmailSection(_ section: GmailAccountSection, rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SitePreviewSectionHeader(
                account: section.account,
                detail: String.localizedStringWithFormat(Strings.unreadCount, section.unreadCount),
                url: section.inboxUrl,
                create: section.composeUrl.map { .init(title: Strings.compose, url: $0) },
                onOpen: onOpen
            )
            sectionBody(status: section.status, isEmpty: section.messages.isEmpty, emptyText: Strings.noUnreadMail) {
                ForEach(section.messages.prefix(rows)) { message in
                    SitePreviewRow(url: URL(string: message.url) ?? section.inboxUrl, onOpen: onOpen) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(message.from.name ?? message.from.email)
                                    .fontWeight(.semibold)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                SitePreviewTime(timestamp: message.receivedAt)
                            }
                            Text(message.subject.isEmpty ? Strings.noSubject : message.subject)
                                .lineLimit(1)
                            if !message.snippet.isEmpty {
                                Text(message.snippet)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Notion

    private func notionSection(_ section: NotionWorkspaceSection, rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SitePreviewSectionHeader(
                account: section.account,
                detail: section.workspace.name,
                url: section.workspace.url,
                create: section.newPageUrl.map { .init(title: Strings.newPage, url: $0) },
                onOpen: onOpen
            )
            sectionBody(status: section.status, isEmpty: section.pages.isEmpty, emptyText: Strings.noRecentPages) {
                ForEach(section.pages.prefix(rows)) { page in
                    SitePreviewRow(url: page.url, onOpen: onOpen) {
                        HStack(spacing: 8) {
                            SitePreviewIcon(
                                image: page.icon,
                                fallbackSymbol: page.kind == .database ? "tablecells" : "doc.text"
                            )
                            Text(page.title.isEmpty ? Strings.untitled : page.title)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            SitePreviewTime(timestamp: page.visitedAt)
                        }
                    }
                }
            }
        }
    }

    // MARK: Linear

    private func linearSection(_ section: LinearWorkspaceSection, rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SitePreviewSectionHeader(
                account: section.account,
                detail: section.organization.name,
                url: section.assigned?.url ?? section.created?.url
                    ?? URL(string: "https://linear.app/\(section.organization.urlKey)"),
                onOpen: onOpen
            )
            sectionBody(status: section.status, isEmpty: false, emptyText: "") {
                if let assigned = section.assigned {
                    linearList(title: Strings.assignedToMe, list: assigned, rows: rows)
                }
                if let created = section.created {
                    linearList(title: Strings.createdByMe, list: created, rows: rows)
                }
            }
        }
    }

    private func linearList(title: String, list: LinearWorkspaceSection.IssueList, rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SitePreviewRow(url: list.url, onOpen: onOpen) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if list.issues.isEmpty {
                SitePreviewNote(text: Strings.noOpenIssues)
            }
            ForEach(list.issues.prefix(rows)) { issue in
                SitePreviewRow(url: issue.url, onOpen: onOpen) {
                    HStack(spacing: 8) {
                        LinearStateIcon(state: issue.state)
                        Text(issue.identifier)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize()
                        Text(issue.title)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(issue.state.name)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }
        }
    }

    // MARK: Google Calendar

    private func calendarSection(_ section: GoogleCalendarAccountSection) -> some View {
        let now = Date()
        let layout = SitePreviewCalendarLayout(events: section.events, now: now)
        return VStack(alignment: .leading, spacing: 0) {
            SitePreviewSectionHeader(
                account: section.account,
                detail: section.status == .ok && layout.remainingToday == 0
                    ? Strings.noMoreEventsToday
                    : "",
                url: section.calendarUrl,
                create: section.newEventUrl.map { .init(title: Strings.newEvent, url: $0) },
                onOpen: onOpen
            )
            sectionBody(status: section.status, isEmpty: false, emptyText: "") {
                SitePreviewCalendarTimeline(layout: layout, now: now, onOpen: onOpen)
            }
        }
    }

    @ViewBuilder
    private func sectionBody<Rows: View>(
        status: SitePreviewStatus,
        isEmpty: Bool,
        emptyText: String,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        switch status {
        case .ok:
            if isEmpty {
                SitePreviewNote(text: emptyText)
            } else {
                rows()
            }
        case .signedOut(let signInURL):
            SitePreviewLinkRow(title: Strings.signIn, url: signInURL, onOpen: onOpen)
        case .error:
            SitePreviewNote(text: Strings.loadFailed)
        }
    }

    private enum Strings {
        static let loadFailed = NSLocalizedString(
            "sitePreview.loadFailed", value: "Couldn't load",
            comment: "Site preview hover card - shown when a site's data failed to load")
        static let signIn = NSLocalizedString(
            "sitePreview.signIn", value: "Sign in to see recent items",
            comment: "Site preview hover card - row shown when the profile is signed out of the site")
        static let unreadCount = NSLocalizedString(
            "sitePreview.gmail.unreadCount", value: "%d unread",
            comment: "Site preview hover card - Gmail account header, number of unread emails")
        static let noUnreadMail = NSLocalizedString(
            "sitePreview.gmail.empty", value: "No unread mail",
            comment: "Site preview hover card - Gmail account with no unread emails")
        static let compose = NSLocalizedString(
            "sitePreview.gmail.compose", value: "New Email",
            comment: "Site preview hover card - Gmail account header, + button that starts a new email")
        static let noSubject = NSLocalizedString(
            "sitePreview.gmail.noSubject", value: "(no subject)",
            comment: "Site preview hover card - Gmail email without a subject")
        static let noRecentPages = NSLocalizedString(
            "sitePreview.notion.empty", value: "No recent pages",
            comment: "Site preview hover card - Notion workspace with no recently visited pages")
        static let newPage = NSLocalizedString(
            "sitePreview.notion.newPage", value: "New Page",
            comment: "Site preview hover card - Notion workspace header, + button that creates a page")
        static let untitled = NSLocalizedString(
            "sitePreview.notion.untitled", value: "Untitled",
            comment: "Site preview hover card - Notion page without a title")
        static let assignedToMe = NSLocalizedString(
            "sitePreview.linear.assigned", value: "Assigned to me",
            comment: "Site preview hover card - Linear list of open issues assigned to the user")
        static let createdByMe = NSLocalizedString(
            "sitePreview.linear.created", value: "Created by me",
            comment: "Site preview hover card - Linear list of open issues the user created")
        static let noOpenIssues = NSLocalizedString(
            "sitePreview.linear.empty", value: "No open issues",
            comment: "Site preview hover card - Linear list with no open issues")
        static let noMoreEventsToday = NSLocalizedString(
            "sitePreview.calendar.empty", value: "No more events today",
            comment: "Site preview hover card - Google Calendar account with no events left today")
        static let newEvent = NSLocalizedString(
            "sitePreview.calendar.newEvent", value: "New Event",
            comment: "Site preview hover card - Google Calendar account header, + button that creates an event")
    }
}

/// The bookmark folder preview's surface. The folder preview takes key for its
/// search field, while this card never does, and glass in a window that is not
/// key renders gray in light mode; a white wash brings it level.
struct SitePreviewCardBackground: View {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    private static let lightWashOpacity = 0.75

    var body: some View {
        HoverPanelBackgroundView(cornerRadius: cornerRadius)
            .overlay {
                if colorScheme == .light {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.white.opacity(Self.lightWashOpacity))
                }
            }
    }
}

private struct HoverPanelBackgroundView: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSView {
        HoverPanelBackground.make(cornerRadius: cornerRadius)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct SitePreviewCreateAction {
    let title: String
    let url: URL
}

private struct SitePreviewSectionHeader: View {
    let account: SitePreviewAccount
    let detail: String
    let url: URL?
    var create: SitePreviewCreateAction?
    let onOpen: (URL) -> Void

    var body: some View {
        HStack(spacing: 0) {
            SitePreviewRow(url: url, onOpen: onOpen) {
                HStack(spacing: 8) {
                    SitePreviewAvatar(account: account)
                    Text(account.title)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if let create {
                SitePreviewCreateButton(action: create, onOpen: onOpen)
            }
        }
        .background(Color.primary.opacity(0.04))
    }
}

private struct SitePreviewCreateButton: View {
    let action: SitePreviewCreateAction
    let onOpen: (URL) -> Void
    @State private var isHovered = false

    var body: some View {
        Button {
            onOpen(action.url)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isHovered ? Color.primary.opacity(0.1) : .clear)
                )
        }
        .buttonStyle(.plain)
        .padding(.trailing, 6)
        .onHover { isHovered = $0 }
        .help(action.title)
        .accessibilityLabel(action.title)
    }
}

private struct SitePreviewRow<Content: View>: View {
    let url: URL?
    let onOpen: (URL) -> Void
    @ViewBuilder let content: () -> Content
    @State private var isHovered = false

    var body: some View {
        Button {
            if let url { onOpen(url) }
        } label: {
            content()
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .background(isHovered && url != nil ? Color.primary.opacity(0.06) : .clear)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SitePreviewLinkRow: View {
    let title: String
    let url: URL
    let onOpen: (URL) -> Void

    var body: some View {
        SitePreviewRow(url: url, onOpen: onOpen) {
            Text(title).foregroundStyle(Color.accentColor)
        }
    }
}

private struct SitePreviewNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }
}

private struct SitePreviewTime: View {
    let timestamp: String

    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    var body: some View {
        if let date = SitePreviewDate.parse(timestamp) {
            Text(Self.formatter.localizedString(for: date, relativeTo: Date()))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}

private struct SitePreviewAvatar: View {
    let account: SitePreviewAccount

    var body: some View {
        Group {
            if let avatar = account.avatar, !avatar.isEmoji {
                SitePreviewImageView(image: avatar)
            } else {
                Text(String(account.title.prefix(1)).uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Self.color(for: account.key))
            }
        }
        .frame(width: 18, height: 18)
        .clipShape(Circle())
    }

    private static let palette: [Color] = [.blue, .green, .orange, .pink, .purple, .teal, .indigo]

    private static func color(for key: String) -> Color {
        let sum = key.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[sum % palette.count]
    }
}

private struct SitePreviewIcon: View {
    let image: SitePreviewImage?
    let fallbackSymbol: String

    var body: some View {
        Group {
            if let image {
                SitePreviewImageView(image: image)
            } else {
                Image(systemName: fallbackSymbol)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
    }
}

private struct SitePreviewImageView: View {
    let image: SitePreviewImage

    var body: some View {
        switch image {
        case .emoji(let value):
            Text(value).font(.system(size: 13))
        case .data(let data):
            if let nsImage = NSImage(data: data) {
                Image(nsImage: nsImage).resizable().scaledToFit()
            }
        case .url(let url):
            AsyncImage(url: url) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                Color.primary.opacity(0.08)
            }
        }
    }
}

private extension SitePreviewImage {
    var isEmoji: Bool {
        if case .emoji = self { return true }
        return false
    }
}

/// Linear's state glyphs: drawn from the state's type, tinted with its color.
private struct LinearStateIcon: View {
    let state: LinearIssue.State

    var body: some View {
        let color = Color(nsColor: NSColor(hexString: state.color))
        ZStack {
            switch state.type {
            case .triage, .backlog:
                Circle().strokeBorder(color, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
            case .unstarted, .unknown:
                Circle().strokeBorder(color, lineWidth: 1.5)
            case .started:
                Circle().strokeBorder(color, lineWidth: 1.5)
                HalfCircle().fill(color).padding(3)
            case .completed:
                Image(systemName: "checkmark.circle.fill").resizable().foregroundStyle(color)
            case .canceled:
                Image(systemName: "xmark.circle.fill").resizable().foregroundStyle(color)
            }
        }
        .frame(width: 13, height: 13)
    }

    private struct HalfCircle: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            let center = CGPoint(x: rect.midX, y: rect.midY)
            path.move(to: center)
            path.addArc(center: center, radius: rect.width / 2,
                        startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
            path.closeSubpath()
            return path
        }
    }
}
