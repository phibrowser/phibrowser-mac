// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI

/// One Profile's history for the Library, newest first: a row per page and day, or its archived tabs.
@MainActor @Observable
final class LibraryHistoryModel {
    enum Row: Identifiable, Equatable {
        case day(Date)
        case page(HistoryGroup)
        case archive(ArchivedHistoryTab)

        var id: String {
            switch self {
            case .day(let day): return "day-\(day.timeIntervalSince1970)"
            case .page(let page): return "page-\(page.day.timeIntervalSince1970)-\(page.latest.url)"
            case .archive(let archive): return "archive-\(archive.id)"
            }
        }
    }

    private(set) var tab = NativeHistoryTab.visits
    private(set) var source = ArchiveSource.all
    /// Spaces with archived tabs, for the archives' filter.
    private(set) var sourceSpaces: [ArchiveSpace] = []
    private(set) var rows: [Row] = []
    private(set) var next: HistoryCursor?
    private(set) var hasLoaded = false
    private(set) var error: String?
    /// The rows without their day headers.
    @ObservationIgnored private var items: [Row] = [] {
        didSet { rows = withDayHeaders(items) }
    }
    @ObservationIgnored private var query: HistoryQuery?
    @ObservationIgnored private let provider: any NativeHistoryProviding
    @ObservationIgnored private let archive: any NativeArchiveProviding
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let now: () -> Date

    private static let pageLimit = 150
    /// The most visits Chromium deletes at once.
    private static let deletionLimit = 500

    init(provider: any NativeHistoryProviding, archive: any NativeArchiveProviding,
         calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.provider = provider
        self.archive = archive
        self.calendar = calendar
        self.now = now
    }

    /// Loading the same list again refreshes it without shortening it. Only archives have a `source`.
    func load(_ tab: NativeHistoryTab, profileID: String, keyword: String, source: ArchiveSource = .all) async {
        let refreshing = self.tab == tab && self.source == source
            && query?.profileID == profileID && query?.filter.keyword == keyword
        let count = refreshing ? items.count : 0
        do {
            let query = try HistoryQuery(profileID: profileID, filter: HistoryFilter(keyword: keyword, source: source),
                                         now: now(), calendar: calendar)
            var loaded: [Row] = []
            var cursor: HistoryCursor?
            repeat {
                let page = try await fetch(tab, query: query, cursor: cursor)
                loaded += page.items
                cursor = page.next
            } while cursor != nil && loaded.count < count
            let spaces = tab == .archives ? await archive.sourceSpaces(profileID: profileID) : []
            guard !Task.isCancelled else { return }
            sourceSpaces = spaces
            self.query = query
            items = loaded
            next = cursor
            error = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            query = nil
            items = []
            next = nil
            self.error = error.localizedDescription
        }
        self.tab = tab
        self.source = source
        hasLoaded = true
    }

    func loadMore() async {
        guard let query, let cursor = next,
              let page = try? await fetch(tab, query: query, cursor: cursor),
              next == cursor else { return }
        items += page.items
        next = page.next
    }

    private func fetch(_ tab: NativeHistoryTab, query: HistoryQuery,
                       cursor: HistoryCursor?) async throws -> (items: [Row], next: HistoryCursor?) {
        switch tab {
        case .visits:
            let page = try await provider.groups(query, cursor: cursor, limit: Self.pageLimit)
            return (page.items.map(Row.page), page.next)
        case .archives:
            let page = try await archive.archives(query, cursor: cursor, limit: Self.pageLimit)
            return (page.items.map(Row.archive), page.next)
        }
    }

    /// Deletes every visit behind the row, so an earlier one doesn't take its place.
    func delete(_ page: HistoryGroup) async throws {
        guard let query else { return }
        var ids: [String] = []
        var cursor: HistoryCursor?
        repeat {
            let visits = try await provider.groupVisits(page, query: query, cursor: cursor)
            ids += visits.items.map(\.id)
            cursor = visits.next
        } while cursor != nil
        for start in stride(from: 0, to: ids.count, by: Self.deletionLimit) {
            let batch = Set(ids[start..<min(ids.count, start + Self.deletionLimit)])
            let result = try await provider.delete(batch, profileID: query.profileID)
            guard result.failed.isEmpty, result.unknown.isEmpty else { throw HistoryFailure.unavailable }
        }
        remove(.page(page))
    }

    func delete(_ archived: ArchivedHistoryTab) async throws {
        let result = try await archive.delete([archived.id], profileID: archived.profileID)
        guard result.failed.isEmpty, result.unknown.isEmpty else { throw HistoryFailure.unavailable }
        remove(.archive(archived))
    }

    /// Reopens the archived tabs in `spaceID`, which takes them out of the archive.
    func restore(_ archived: ArchivedHistoryTab, to spaceID: String) async throws {
        guard try await archive.restore([archived], targetSpace: spaceID).restored.contains(archived.id) else {
            throw HistoryFailure.unavailable
        }
        remove(.archive(archived))
    }

    /// Where an archive whose own Space is gone can be restored.
    func restoreSpaces(for archived: ArchivedHistoryTab) async -> [ArchiveSpace] {
        await archive.restoreSpaces(profileID: archived.profileID)
    }

    private func remove(_ row: Row) {
        items.removeAll { $0.id == row.id }
    }

    private func withDayHeaders(_ items: [Row]) -> [Row] {
        var rows: [Row] = []
        var last: Date?
        for item in items {
            let day: Date
            switch item {
            case .day(let date): day = date
            case .page(let page): day = page.day
            case .archive(let archive): day = calendar.startOfDay(for: archive.date)
            }
            if day != last {
                rows.append(.day(day))
                last = day
            }
            rows.append(item)
        }
        return rows
    }
}

/// Library's History: search, and a list by day of visited pages or archived tabs. The full History page stays in its own tab.
struct LibraryHistoryView: View {
    let browserState: BrowserState
    /// Beside the page in the Library sidebar: narrow margins.
    let compact: Bool
    let dismiss: () -> Void

    private struct LoadKey: Equatable {
        var profileID: String
        var tab = NativeHistoryTab.visits
        var keyword = ""
        /// Applies to the archives only.
        var source = ArchiveSource.all
        /// Bumped to load the same list again.
        var revision = 0
    }

    @State private var model: LibraryHistoryModel
    @State private var key: LoadKey
    /// New records wait until the list is back at its top, so they never push the rows being read.
    @State private var isAtTop = true
    @State private var hasNewRecords = false
    @State private var pendingDeletion: LibraryHistoryModel.Row?
    @State private var pendingRestore: PendingRestore?
    @Environment(\.librarySearchRowInset) private var searchRowInset
    @Environment(\.phiTheme) private var theme
    @Environment(\.phiAppearance) private var appearance

    /// An archive whose Space is gone, with the Spaces to choose from.
    private struct PendingRestore {
        let archive: ArchivedHistoryTab
        let spaces: [ArchiveSpace]
    }

    init(browserState: BrowserState, compact: Bool, dismiss: @escaping () -> Void) {
        self.browserState = browserState
        self.compact = compact
        self.dismiss = dismiss
        _key = State(initialValue: LoadKey(profileID: browserState.profileId))
        _model = State(initialValue: LibraryHistoryModel(provider: ChromiumHistoryProvider(),
                                                         archive: LocalArchiveProvider(store: browserState.localStore)))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                DownloadsSearchField(text: $key.keyword, placeholder: NSLocalizedString("history.search.placeholder", value: "Search History", comment: "History - Placeholder of the search field"),
                                     isSubtle: compact)
                    .frame(height: 32)
                if key.tab == .archives { sourceFilter }
            }
            .padding([.horizontal, .top], compact ? 10 : 16)
            .padding(.leading, searchRowInset)
            tabPicker
                .padding(.horizontal, compact ? 10 : 16)
                .padding(.vertical, 10)
            if !model.hasLoaded || model.tab != key.tab {
                Color.clear
            } else if let error = model.error {
                message(NSLocalizedString("history.loadError.title", value: "Couldn't Load History", comment: "History - Title when results fail to load"),
                        symbol: "exclamationmark.triangle", detail: error) {
                    Button(NSLocalizedString("history.list.tryAgain", value: "Try Again", comment: "History - Retry a failed load")) { key.revision += 1 }
                }
            } else if model.rows.isEmpty {
                if !key.keyword.isEmpty || (key.tab == .archives && key.source != .all) {
                    message(NSLocalizedString("history.noResults.title", value: "No Results", comment: "History - No results while a website filter is active"), symbol: "magnifyingglass")
                } else if key.tab == .archives {
                    message(NSLocalizedString("history.empty.title.archives", value: "No Archived Tabs", comment: "History - Empty Archived tab title"), symbol: "archivebox",
                            detail: NSLocalizedString("history.empty.message.archives", value: "Tabs closed by Auto Archive will appear here.", comment: "History - Empty Archived tab message"))
                } else {
                    message(NSLocalizedString("history.empty.title.visits", value: "No History", comment: "History - Empty Visits tab title"), symbol: "clock")
                }
            } else {
                list
            }
        }
        .frame(maxWidth: 800)
        .padding(.horizontal, compact ? 0 : 80)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: key) {
            // Typing and bursts of visits settle first.
            if model.hasLoaded, model.tab == key.tab, model.source == key.source {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            await model.load(key.tab, profileID: key.profileID, keyword: key.keyword, source: key.source)
        }
        .onReceive(browserState.$profileId) { profileID in
            guard profileID != key.profileID else { return }
            key.profileID = profileID
            key.source = .all
        }
        .onReceive(NotificationCenter.default.publisher(for: .phiNativeHistoryChanged)) { notification in
            guard key.tab == .visits, notification.userInfo?["profileId"] as? String == key.profileID else { return }
            recordsChanged(deleted: notification.userInfo?["deleted"] as? Bool == true)
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalStore.tabArchiveChanged, object: browserState.localStore)
            .receive(on: DispatchQueue.main)) { _ in
            if key.tab == .archives { recordsChanged(deleted: false) }
        }
        .onChange(of: isAtTop) {
            guard isAtTop, hasNewRecords else { return }
            hasNewRecords = false
            key.revision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            key.revision += 1
        }
        .confirmationDialog(
            deletionTitle,
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { row in
            Button(NSLocalizedString("history.delete.confirmButton", value: "Delete", comment: "History - Confirm deletion"), role: .destructive) { delete(row) }
        } message: { _ in
            Text(NSLocalizedString("history.delete.confirmMessage", value: "This action can't be undone.", comment: "History - Delete confirmation message"))
        }
        .confirmationDialog(
            NSLocalizedString("history.restore.chooseSpaceTitle", value: "Choose a Space", comment: "History - Title of the sheet restoring archived tabs whose source Space was deleted"),
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
            presenting: pendingRestore
        ) { pending in
            ForEach(pending.spaces) { space in
                Button { restore(pending.archive, to: space.id) } label: { Text(verbatim: space.name) }
            }
        } message: { _ in
            Text(verbatim: HistoryFailure.archiveSpaceMissing.localizedDescription)
        }
    }

    private var tabPicker: some View {
        Picker(NSLocalizedString("history.tabPicker.label", value: "Source", comment: "History - Accessibility label of the Visits and Archived picker"), selection: $key.tab) {
            Text(NSLocalizedString("history.title", value: "History", comment: "History - Page title")).tag(NativeHistoryTab.visits)
            Text(NSLocalizedString("history.tab.archives", value: "Archived", comment: "History - Tab listing archived tabs")).tag(NativeHistoryTab.archives)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: compact ? .infinity : 240)
    }

    private var sourceFilter: some View {
        Menu {
            Picker(selection: $key.source) {
                Text(NSLocalizedString("history.archiveFilter.all", value: "All", comment: "History - Archived Tabs filter menu: show archives from every source")).tag(ArchiveSource.all)
                ForEach(model.sourceSpaces) { Text(verbatim: $0.name).tag(ArchiveSource.space($0.id)) }
                Divider()
                Text(NSLocalizedString("history.archiveFilter.kiosk", value: "Kiosk", comment: "History - Archived Tabs filter menu: show only archives from Kiosk windows")).tag(ArchiveSource.kiosk)
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: key.source == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .accessibilityLabel(sourceFilterTitle)
        }
        .fixedSize()
        .tint(ThemedColor.themeColor.swiftUIColor(theme: theme, appearance: appearance))
        .help(sourceFilterTitle)
        .accessibilityIdentifier("library.history.source")
    }

    private var sourceFilterTitle: String {
        NSLocalizedString("history.options.help.archives", value: "Filter archived tabs", comment: "History - Tooltip of the filter button on the Archived tab")
    }

    private var deletionTitle: String {
        if case .archive = pendingDeletion {
            return NSLocalizedString("library.history.deleteArchiveTitle", value: "Delete this archived tab?", comment: "Library History - Confirmation title before deleting one archived tab")
        }
        return NSLocalizedString("library.history.deleteTitle", value: "Delete this page from History?", comment: "Library History - Confirmation title before deleting a page's visits on one day")
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.rows) { row in
                    switch row {
                    case .day(let day):
                        Text(verbatim: Self.title(for: day))
                            .font(.system(size: 13, weight: .semibold))
                            .themedForeground(.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.top, 16)
                            .padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                    case .page(let page):
                        LibraryHistoryRow(profileID: page.latest.profileID, title: page.latest.displayTitle,
                                          hosts: page.latest.host, urls: [page.latest.url]) { open(page) }
                            .contextMenu { menu(for: page) }
                    case .archive(let archive):
                        LibraryHistoryRow(profileID: archive.profileID,
                                          title: archive.members.map(\.title).joined(separator: "  |  "),
                                          hosts: archive.members.compactMap { historyURLHost($0.url) }.joined(separator: "  |  "),
                                          urls: archive.members.map(\.url)) { restore(archive) }
                            .contextMenu { menu(for: archive) }
                    }
                }
                if model.next != nil {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .task(id: model.next) { await model.loadMore() }
                }
            }
            .padding(.horizontal, compact ? 4 : 20)
            .padding(.bottom, 16)
            .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY > -1 } action: { isAtTop = $0 }
        }
        // A new search or tab starts at the top.
        .id([key.tab.rawValue, key.keyword])
    }

    @ViewBuilder
    private func menu(for page: HistoryGroup) -> some View {
        Button(NSLocalizedString("history.menu.openInNewTab", value: "Open in New Tab", comment: "History - Open a visited page in a new tab")) { open(page) }
        commonMenuItems(for: .page(page), urls: [page.latest.url])
    }

    @ViewBuilder
    private func menu(for archive: ArchivedHistoryTab) -> some View {
        Button(NSLocalizedString("history.menu.restore", value: "Restore", comment: "History - Restore an archived tab")) { restore(archive) }
        commonMenuItems(for: .archive(archive), urls: archive.members.map(\.url))
    }

    @ViewBuilder
    private func commonMenuItems(for row: LibraryHistoryModel.Row, urls: [String]) -> some View {
        Button(NSLocalizedString("history.menu.copyLink", value: "Copy Link", comment: "History - Copy a page URL")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urls.joined(separator: "\n"), forType: .string)
        }
        Divider()
        Button(NSLocalizedString("history.menu.delete", value: "Delete…", comment: "History - Delete the selected record")) { pendingDeletion = row }
    }

    private func message(_ title: String, symbol: String, detail: String? = nil,
                         @ViewBuilder action: () -> some View = { EmptyView() }) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 36))
            Text(verbatim: title)
            if let detail {
                Text(verbatim: detail)
                    .font(.callout)
                    .multilineTextAlignment(.center)
            }
            action()
        }
        .themedForeground(.textSecondary)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open(_ page: HistoryGroup) {
        browserState.createTab(page.latest.url)
        dismiss()
    }

    private func recordsChanged(deleted: Bool) {
        if isAtTop || deleted {
            key.revision += 1
        } else {
            hasNewRecords = true
        }
    }

    /// Goes back to the Space the tabs came from; when that is gone, asks for another.
    private func restore(_ archive: ArchivedHistoryTab) {
        guard !archive.spaceAvailable else { return restore(archive, to: archive.spaceID) }
        Task { pendingRestore = PendingRestore(archive: archive, spaces: await model.restoreSpaces(for: archive)) }
    }

    private func restore(_ archive: ArchivedHistoryTab, to spaceID: String) {
        Task {
            do {
                try await model.restore(archive, to: spaceID)
                dismiss()
            } catch {
                AppLogWarn("[LibraryHistory] Restore failed: \(error)")
                OverlayToastCenter.shared.show(
                    title: NSLocalizedString("history.openFailure.message", value: "Some pages didn't open.", comment: "History - Status after some pages failed to open or restore"),
                    in: .activeWindow)
            }
        }
    }

    private func delete(_ row: LibraryHistoryModel.Row) {
        Task {
            do {
                switch row {
                case .page(let page): try await model.delete(page)
                case .archive(let archive): try await model.delete(archive)
                case .day: break
                }
            } catch {
                AppLogWarn("[LibraryHistory] Delete failed: \(error)")
                OverlayToastCenter.shared.show(
                    title: String.localizedStringWithFormat(NSLocalizedString("history.message.deleteFailed", value: "Couldn't delete: %@", comment: "History - Deletion request failed"), error.localizedDescription),
                    in: .activeWindow)
            }
        }
    }

    static func title(for day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) {
            return NSLocalizedString("history.list.today", value: "Today", comment: "History - Day header for today")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return NSLocalizedString("history.list.yesterday", value: "Yesterday", comment: "History - Day header for yesterday")
        }
        let style = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.wide).day()
        let sameYear = calendar.isDate(day, equalTo: now, toGranularity: .year)
        return day.formatted(sameYear ? style : style.year())
    }
}

private struct LibraryHistoryRow: View {
    let profileID: String
    let title: String
    let hosts: String
    /// More than one for the panes of an archived split.
    let urls: [String]
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                HistoryFaviconImage(loader: HistoryFavicons.load, profileID: profileID, url: urls.first ?? "")
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 13))
                        .themedForeground(.textPrimary)
                    if !hosts.isEmpty {
                        Text(verbatim: hosts)
                            .font(.system(size: 11))
                            .themedForeground(.textSecondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .themedFill(.textPrimary.withAlphaComponent(0.05))
                    .opacity(isHovered ? 1 : 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(urls.joined(separator: "\n"))
    }
}
