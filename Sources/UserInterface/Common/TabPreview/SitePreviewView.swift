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

    /// Five Gmail messages; about ten Notion pages or Linear issues. Taller
    /// content scrolls.
    private static let maxHeight: CGFloat = 295

    var body: some View {
        let entry = store.entries[key]
        let create = entry?.preview.flatMap(Self.createAction)
        SitePreviewHeightCap(maxHeight: Self.maxHeight) {
            ScrollView(.vertical) {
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
            .scrollBounceBehavior(.basedOnSize)
        }
        .overlay(alignment: .bottomTrailing) {
            if let create {
                SitePreviewCreateButton(action: create, onOpen: onOpen)
            }
        }
    }

    /// Gmail and Calendar cover only the URL's account; Notion creates in the
    /// hovered workspace, or the first one that allows it.
    private static func createAction(for preview: SitePreview) -> SitePreviewCreateAction? {
        guard preview.status == .ok else { return nil }
        switch preview {
        case .gmail(let gmail):
            return gmail.accounts.lazy.compactMap(\.composeUrl).first
                .map { .init(title: Strings.compose, url: $0) }
        case .notion(let notion):
            let workspaces = notion.workspaces.filter { $0.newPageUrl != nil }
            let workspace = workspaces.first { $0.account.matchesUrl } ?? workspaces.first
            return workspace?.newPageUrl.map { .init(title: Strings.newPage, url: $0) }
        case .googleCalendar(let calendar):
            return calendar.accounts.lazy.compactMap(\.newEventUrl).first
                .map { .init(title: Strings.newEvent, url: $0) }
        case .linear:
            return nil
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
                ForEach(gmail.accounts, id: \.account.key) { gmailSection($0) }
            case .notion(let notion):
                let titled = notion.workspaces.count > 1
                ForEach(notion.workspaces, id: \.workspace.id) { notionSection($0, titled: titled) }
            case .linear(let linear):
                let titled = linear.workspaces.count > 1
                ForEach(linear.workspaces, id: \.organization.id) { linearSection($0, titled: titled) }
            case .googleCalendar(let calendar):
                ForEach(calendar.accounts, id: \.account.key) { calendarSection($0) }
            }
        }
    }

    // MARK: Gmail

    private func gmailSection(_ section: GmailAccountSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionBody(status: section.status, isEmpty: section.messages.isEmpty, emptyText: Strings.noUnreadMail) {
                ForEach(section.messages) { message in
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

    private func notionSection(_ section: NotionWorkspaceSection, titled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if titled {
                SitePreviewSectionTitle(title: section.workspace.name, url: section.workspace.url, onOpen: onOpen)
            }
            sectionBody(status: section.status, isEmpty: section.pages.isEmpty, emptyText: Strings.noRecentPages) {
                ForEach(section.pages) { page in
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

    private func linearSection(_ section: LinearWorkspaceSection, titled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if titled {
                SitePreviewSectionTitle(
                    title: section.organization.name,
                    url: URL(string: "https://linear.app/\(section.organization.urlKey)"),
                    onOpen: onOpen
                )
            }
            sectionBody(status: section.status, isEmpty: false, emptyText: "") {
                if let assigned = section.assigned {
                    linearList(title: Strings.assignedToMe, list: assigned)
                }
                if let created = section.created {
                    linearList(title: Strings.createdByMe, list: created)
                }
            }
        }
    }

    private func linearList(title: String, list: LinearWorkspaceSection.IssueList) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SitePreviewRow(url: list.url, onOpen: onOpen) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if list.issues.isEmpty {
                SitePreviewNote(text: Strings.noOpenIssues)
            }
            ForEach(list.issues) { issue in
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
        static let noUnreadMail = NSLocalizedString(
            "sitePreview.gmail.empty", value: "No unread mail",
            comment: "Site preview hover card - Gmail account with no unread emails")
        static let compose = NSLocalizedString(
            "sitePreview.gmail.compose", value: "New Email",
            comment: "Site preview hover card - + button that starts a new Gmail email")
        static let noSubject = NSLocalizedString(
            "sitePreview.gmail.noSubject", value: "(no subject)",
            comment: "Site preview hover card - Gmail email without a subject")
        static let noRecentPages = NSLocalizedString(
            "sitePreview.notion.empty", value: "No recent pages",
            comment: "Site preview hover card - Notion workspace with no recently visited pages")
        static let newPage = NSLocalizedString(
            "sitePreview.notion.newPage", value: "New Page",
            comment: "Site preview hover card - + button that creates a Notion page")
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
        static let newEvent = NSLocalizedString(
            "sitePreview.calendar.newEvent", value: "New Event",
            comment: "Site preview hover card - + button that creates a Google Calendar event")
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

/// Sizes its scroll view to the content's height, up to `maxHeight`. The card
/// panel takes its size from the hosting view's fitting size, so the height
/// has to come from layout rather than from a measured state value.
private struct SitePreviewHeightCap: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct SitePreviewCreateAction {
    let title: String
    let url: URL
}

/// Names a Notion or Linear workspace when the card lists more than one.
private struct SitePreviewSectionTitle: View {
    let title: String
    let url: URL?
    let onOpen: (URL) -> Void

    var body: some View {
        SitePreviewRow(url: url, onOpen: onOpen) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
    }
}

/// Floats over the card's bottom-right corner and stays put while it scrolls.
private struct SitePreviewCreateButton: View {
    let action: SitePreviewCreateAction
    let onOpen: (URL) -> Void
    @State private var isHovered = false

    private static let diameter: CGFloat = 30
    private static let margin: CGFloat = 8

    var body: some View {
        Placement(margin: Self.margin) {
            button
        }
    }

    /// Bottom-trailing inset by `margin`, or vertically centered when the
    /// content is too short for the margin above the button.
    private struct Placement: Layout {
        let margin: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            proposal.replacingUnspecifiedDimensions()
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let button = subviews.first else { return }
            let size = button.sizeThatFits(.unspecified)
            let y = bounds.height >= size.height + 2 * margin
                ? bounds.maxY - margin - size.height
                : bounds.midY - size.height / 2
            button.place(at: CGPoint(x: bounds.maxX - margin - size.width, y: y), proposal: ProposedViewSize(size))
        }
    }

    private var button: some View {
        Button {
            onOpen(action.url)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Self.diameter, height: Self.diameter)
                .background {
                    Circle()
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(Circle().fill(Color.primary.opacity(isHovered ? 0.06 : 0)))
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
