// Copyright 2026 Phinomenon Inc.
import AppKit
import SwiftUI

/// The History page. With `--native-history-mock` (Debug) every data source and mutation is an in-memory fixture.
struct NativeHistoryView: View {
    @Bindable var model: NativeHistoryModel
    var restricted = false
    /// A sidebar's width: search and one menu instead of the page's header row and date strip.
    var compact = false
    /// Presents the delete confirmation; nil (the hostless demo) falls back to a SwiftUI alert.
    var presentDeleteConfirmation: ((HistoryDeleteConfirmation) -> Void)?
    @State private var showReceipts = false
    @State private var showClearHistory = false
    @State private var searchFocus = 0
    @State private var hourJump: Date?
    @State private var hourJumpRequest = 0
    @State private var dateChipHovered = false
    @State private var dateClearHovered = false
    /// The page shows only its background until the first results arrive, so it never flashes an empty list.
    @State private var revealed = false
    /// The query the current results were loaded for; showing the page again with the same one needs no reload.
    @State private var loadedKey: String?
    @State private var loadedKeyword = ""

    private enum Metrics {
        static let horizontalInset: CGFloat = 24
        static let topInset: CGFloat = 24
        static let searchWidth: CGFloat = 280
        static let bottomBarHeight: CGFloat = 40
        static let recentDayCount = 7
        static let compactInset: CGFloat = 10
    }

    private var horizontalInset: CGFloat { compact ? Metrics.compactInset : Metrics.horizontalInset }

    private var reloadKey: String {
        "\(model.profileID)|\(model.tab)|\(model.filter)|\(model.usesGroups)|\(model.scenario)"
    }
    private var calendar: Calendar { model.query?.calendar ?? .current }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if compact { compactHeader } else { header }
            if restricted {
                ContentUnavailableView(NSLocalizedString("history.unavailable.title", value: "History Unavailable", comment: "History - Title when the page is opened from a private window"), systemImage: "eye.slash",
                    description: Text(NSLocalizedString("history.unavailable.message", value: "Open History from a regular window. Private browsing doesn't keep history.", comment: "History - Explains why History isn't shown in a private window")))
            } else if !model.enabled {
                ContentUnavailableView("Demo Disabled", systemImage: "pause.circle",
                    description: Text(verbatim: "Relaunch with --native-history-mock to turn the demo back on."))
            } else {
                VStack(spacing: 0) {
                    results
                    bottomBar
                }
                .animation(.snappy(duration: 0.2), value: showsBottomBar)
            }
        }
        .opacity(revealed ? 1 : 0)
        .accessibilityHidden(!revealed)
        .overlay(alignment: .bottom) { floatingBars }
        .task(id: reloadKey) {
            guard !restricted, !(loadedKey == reloadKey && model.hasLoadedResults) else { return }
            // Starting the query change here, not in a separate onChange, keeps it ahead of the reload below.
            if let loadedKey, loadedKey != reloadKey { model.beginQueryChange() }
            // Debounce typing only; dates, websites and the first load run at once.
            if revealed && model.filter.keyword != loadedKeyword {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            loadedKey = reloadKey
            loadedKeyword = model.filter.keyword
            await model.reload()
        }
        .onAppear { if isFirstContentReady { revealed = true } }
        .onChange(of: isFirstContentReady) { _, ready in if ready { revealed = true } }
        .task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            revealed = true
        }
        .task(id: model.message) {
            guard model.message != nil else { return }
            let current = model.message
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if model.message == current { model.message = nil }
        }
        .onDisappear { model.suspend() }
        .onChange(of: model.loading) { _, loading in
            if !loading && !showsList { model.pendingListFocus = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in model.refreshSuggested = true }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in model.refreshSuggested = true }
        .background(HistoryKeyboardHandler(find: {
            model.pendingListFocus = false
            searchFocus += 1
        }, selectAll: {
            guard !model.usesGroups else { return }
            model.startSelecting(nil)
            model.selectLoaded()
        }, escape: {
            if model.contextAnchor != nil { model.closeContext(); return true }
            if model.selecting { endSelection(); return true }
            return false
        }))
        .onChange(of: model.pendingDelete?.id) { _, id in
            guard id != nil, let request = model.pendingDelete, let presentDeleteConfirmation else { return }
            presentDeleteConfirmation(request)
        }
        .alert(model.pendingDelete?.title ?? "",
               isPresented: Binding(get: { presentDeleteConfirmation == nil && model.pendingDelete != nil },
                                    set: { if !$0 { model.pendingDelete = nil } }),
               presenting: model.pendingDelete) { request in
            Button(NSLocalizedString("history.delete.confirmButton", value: "Delete", comment: "History - Confirm deletion"), role: .destructive) {
                Task { await model.confirmDelete(request) }
            }
            Button(NSLocalizedString("history.delete.cancelButton", value: "Cancel", comment: "History - Cancel deletion"), role: .cancel) {}
        } message: { _ in
            Text(NSLocalizedString("history.delete.confirmMessage", value: "This action can't be undone.", comment: "History - Delete confirmation message"))
        }
        .sheet(item: spaceChoice) { _ in restoreSpaceSheet }
        .sheet(isPresented: $showReceipts) { receiptSheet }
        .sheet(isPresented: $showClearHistory) {
            HistoryClearSheet { period, includeSiteData in
                Task { await model.clearHistory(period, includeSiteData: includeSiteData) }
            }
        }
        .sheet(isPresented: $model.showRecent) { recentlyClosedSheet }
        .accessibilityIdentifier("nativeHistory.demo")
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                Text(NSLocalizedString("history.title", value: "History", comment: "History - Page title")).font(.system(size: 28, weight: .bold)).fixedSize()
                scopeTabs.padding(.leading, 4)
                Spacer(minLength: 12)
                if model.tab == .visits && !restricted && model.enabled {
                    Button {
                        showClearHistory = true
                    } label: {
                        Text(NSLocalizedString("history.clearHistory.openButton", value: "Clear History…", comment: "History - Button next to the search field that opens Clear History"))
                    }
                    .fixedSize()
                    .disabled(model.busy || model.opening)
                }
                HistorySearchField(text: $model.filter.keyword, host: $model.filter.host, focus: searchFocus,
                                   placeholder: NSLocalizedString("history.search.placeholder", value: "Search History", comment: "History - Placeholder of the search field")) {
                    Task { await model.reload() }
                }
                .frame(minWidth: 160, idealWidth: Metrics.searchWidth, maxWidth: Metrics.searchWidth)
                .accessibilityIdentifier("nativeHistory.search")
                optionsMenu
            }
            if !restricted && model.enabled {
                dayStrip
                if model.tab == .visits, selectedDay != nil, !hourStarts.isEmpty { hourStrip }
                activeFilters
            }
        }
        .padding(.horizontal, Metrics.horizontalInset)
        .padding(.top, Metrics.topInset)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compactHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                HistorySearchField(text: $model.filter.keyword, host: $model.filter.host, focus: searchFocus,
                                   placeholder: NSLocalizedString("history.search.placeholder", value: "Search History", comment: "History - Placeholder of the search field")) {
                    Task { await model.reload() }
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                .accessibilityIdentifier("nativeHistory.search")
                compactMenu
            }
            if !restricted && model.enabled { activeFilters }
        }
        .padding(Metrics.compactInset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The page header's tabs, options and Clear History, in one menu.
    private var compactMenu: some View {
        Menu {
            Picker(selection: Binding(get: { model.tab }, set: { model.setTab($0) })) {
                Text(NSLocalizedString("history.tab.visits", value: "Visits", comment: "History - Tab listing visited pages")).tag(NativeHistoryTab.visits)
                Text(NSLocalizedString("history.tab.archives", value: "Archived", comment: "History - Tab listing archived tabs")).tag(NativeHistoryTab.archives)
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            Divider()
            if model.tab == .archives {
                archiveFilterPickers
            } else {
                Toggle(NSLocalizedString("history.options.groupVisits", value: "Group Repeated Visits", comment: "History - Options menu toggle grouping visits to the same page"), isOn: $model.grouped).disabled(model.selecting)
                Divider()
                Button(NSLocalizedString("history.clearHistory.openButton", value: "Clear History…", comment: "History - Button next to the search field that opens Clear History")) {
                    showClearHistory = true
                }
            }
            if model.isDemo { demoMenuItems }
        } label: {
            Image(systemName: optionsActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .menuIndicator(.hidden).fixedSize()
        .disabled(model.busy || model.opening || restricted)
        .help(NSLocalizedString("history.options.help.visits", value: "View options", comment: "History - Tooltip of the options button on the Visits tab"))
        .accessibilityLabel(NSLocalizedString("history.options.label", value: "Options", comment: "History - Accessibility label of the options button"))
    }

    private var scopeTabs: some View {
        Picker(NSLocalizedString("history.tabPicker.label", value: "Source", comment: "History - Accessibility label of the Visits and Archived picker"), selection: Binding(get: { model.tab }, set: { model.setTab($0) })) {
            Text(NSLocalizedString("history.tab.visits", value: "Visits", comment: "History - Tab listing visited pages")).tag(NativeHistoryTab.visits)
            Text(NSLocalizedString("history.tab.archives", value: "Archived", comment: "History - Tab listing archived tabs")).tag(NativeHistoryTab.archives)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(model.busy || model.opening)
    }

    private func scopeToggle<Label: View>(isOn: Bool, action: @escaping () -> Void,
                                          @ViewBuilder label: () -> Label) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() }), label: label)
            .toggleStyle(.button)
    }

    private var dayStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                scopeToggle(isOn: model.filter.range == .all, action: { model.filter.range = .all }) {
                    Text(NSLocalizedString("history.dateFilter.allDates", value: "All Dates", comment: "History - Date chip that removes the date filter"))
                }
                ForEach(recentDays, id: \.self) { day in
                    scopeToggle(isOn: selectedDay == day, action: { select(day) }) {
                        Text(verbatim: dayChipTitle(day))
                    }
                }
                scopeToggle(isOn: customRangeSelected, action: { model.showCalendar = true }) {
                    if customRangeSelected {
                        Label(dateTitle, systemImage: "calendar")
                    } else {
                        Image(systemName: "calendar")
                    }
                }
                .help(NSLocalizedString("history.dateFilter.calendarHelp", value: "Choose a day or date range", comment: "History - Tooltip of the calendar date chip"))
                .accessibilityLabel(model.tab == .visits
                    ? NSLocalizedString("history.dateFilter.calendarLabel.visits", value: "Visit date", comment: "History - Accessibility label of the calendar chip on the Visits tab")
                    : NSLocalizedString("history.dateFilter.calendarLabel.archives", value: "Archive date", comment: "History - Accessibility label of the calendar chip on the Archived tab"))
                .popover(isPresented: $model.showCalendar, arrowEdge: .bottom) {
                    HistoryCalendarPicker(filter: model.filter, dateLabel: model.tab == .visits
                        ? NSLocalizedString("history.calendar.title.visits", value: "Visit dates", comment: "History - Calendar title on the Visits tab")
                        : NSLocalizedString("history.calendar.title.archives", value: "Archive dates", comment: "History - Calendar title on the Archived tab"), apply: { selection in
                        model.filter = selection.applying(to: model.filter)
                        model.showCalendar = false
                    }, clear: {
                        model.filter.range = .all; model.showCalendar = false
                    }, cancel: { model.showCalendar = false })
                }
                .onHover { dateChipHovered = $0 }
                .overlay(alignment: .topTrailing) {
                    if customRangeSelected && (dateChipHovered || dateClearHovered) {
                        Button { model.filter.range = .all; dateClearHovered = false } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                        }
                        .buttonStyle(.plain)
                        .onHover { dateClearHovered = $0 }
                        .offset(x: 5, y: -5)
                        .help(NSLocalizedString("history.dateFilter.clear", value: "Clear dates", comment: "History - Button removing a custom date range"))
                        .accessibilityLabel(NSLocalizedString("history.dateFilter.clear", value: "Clear dates", comment: "History - Button removing a custom date range"))
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: dateChipHovered || dateClearHovered)
            }
            .buttonStyle(.accessoryBar)
            .padding(.top, 6)
            .padding(.trailing, 6)
        }
        .padding(.top, -6)
        .disabled(model.busy || model.opening)
    }

    private var hourStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(hourStarts, id: \.self) { hour in
                    scopeToggle(isOn: hourJump == hour, action: { hourJump = hour; hourJumpRequest += 1 }) {
                        Text(verbatim: hourTitle(hour)).monospacedDigit()
                    }
                }
            }
            .buttonStyle(.accessoryBar)
            .controlSize(.small)
        }
        .accessibilityLabel(NSLocalizedString("history.hourStrip.label", value: "Jump to hour", comment: "History - Accessibility label of the strip of hour buttons"))
    }

    private var optionsMenu: some View {
        Menu {
            if model.tab == .archives {
                archiveFilterPickers
            } else {
                Toggle(NSLocalizedString("history.options.groupVisits", value: "Group Repeated Visits", comment: "History - Options menu toggle grouping visits to the same page"), isOn: $model.grouped).disabled(model.selecting)
            }
            if model.isDemo { demoMenuItems }
        } label: {
            Image(systemName: optionsActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .menuIndicator(.hidden).fixedSize()
        .disabled(model.busy || model.opening || restricted)
        .help(model.tab == .visits
              ? NSLocalizedString("history.options.help.visits", value: "View options", comment: "History - Tooltip of the options button on the Visits tab")
              : NSLocalizedString("history.options.help.archives", value: "Filter archived tabs", comment: "History - Tooltip of the filter button on the Archived tab"))
        .accessibilityLabel(NSLocalizedString("history.options.label", value: "Options", comment: "History - Accessibility label of the options button"))
    }

    @ViewBuilder private var archiveFilterPickers: some View {
                Picker(selection: $model.filter.source) {
                    Text(NSLocalizedString("history.archiveFilter.all", value: "All", comment: "History - Archived Tabs filter menu: show archives from every source")).tag(ArchiveSource.all)
                    ForEach(model.sourceSpaces) { Text(verbatim: $0.name).tag(ArchiveSource.space($0.id)) }
                    Divider()
                    Text(NSLocalizedString("history.archiveFilter.kiosk", value: "Kiosk", comment: "History - Archived Tabs filter menu: show only archives from Kiosk windows"))
                        .tag(ArchiveSource.kiosk)
                } label: {
                    EmptyView()
                }
                .pickerStyle(.inline)
    }

    /// Fixture-only controls; the real page always shows the window's Profile.
    @ViewBuilder private var demoMenuItems: some View {
            Divider()
            Picker("Profile", selection: Binding(get: { model.profileID }, set: { model.setProfile($0) })) {
                Text(verbatim: "Demo Work").tag("demo-work")
                Text(verbatim: "Demo Personal").tag("demo-personal")
            }
            Button("Recently Closed…") { model.showRecent = true }
            Divider()
            Menu("Demo Data") {
                Picker("Scenario", selection: Binding(get: { model.scenario }, set: model.setScenario)) {
                    ForEach(HistoryFixtureScenario.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
                }
                Button("Reset Fixtures") { Task { await model.resetFixtures() } }
                Button("Add a Visit") { Task { await model.simulateArrival() } }
                Button("Operation Receipts…") { showReceipts = true }.disabled(model.receipts.isEmpty)
                Divider()
                Button("Disable Demo") { model.disable() }
            }
    }

    @ViewBuilder private var activeFilters: some View {
        if model.refreshSuggested {
            Button { Task { await model.reload() } } label: {
                Label(NSLocalizedString("history.refreshSuggestion", value: "New activity · Refresh", comment: "History - Link reloading results after new activity"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.link).font(.callout)
        }
    }

    // MARK: Results

    @ViewBuilder private var results: some View {
        Group {
            if let error = model.error {
                ContentUnavailableView {
                    Label(NSLocalizedString("history.loadError.title", value: "Couldn't Load History", comment: "History - Title when results fail to load"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button(NSLocalizedString("history.list.tryAgain", value: "Try Again", comment: "History - Retry a failed load")) { Task { await model.reload() } }
                }
            } else if model.loading && model.isEmpty {
                // The current rows stay up while a query runs; with none to show, a spinner appears only if it is slow.
                DelayedProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.isEmpty {
                if !model.filter.host.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text(NSLocalizedString("history.noResults.title", value: "No Results", comment: "History - No results while a website filter is active"))
                        } icon: {
                            Image(systemName: "magnifyingglass")
                        }
                    } description: {
                        Text(NSLocalizedString("history.noResults.websiteFilterHint", value: "The website filter matches the exact domain. Subdomains aren't included.",
                             comment: "History - Why a website filter can show no results"))
                    }
                } else if hasActiveFilters {
                    ContentUnavailableView.search
                } else {
                    ContentUnavailableView(model.tab == .visits
                        ? NSLocalizedString("history.empty.title.visits", value: "No History", comment: "History - Empty Visits tab title")
                        : NSLocalizedString("history.empty.title.archives", value: "No Archived Tabs", comment: "History - Empty Archived tab title"),
                        systemImage: model.tab == .visits ? "clock" : "archivebox",
                        description: Text(model.tab == .visits
                            ? NSLocalizedString("history.empty.message.visits", value: "Pages you visit will appear here.", comment: "History - Empty Visits tab message")
                            : NSLocalizedString("history.empty.message.archives", value: "Tabs closed by Auto Archive will appear here.", comment: "History - Empty Archived tab message")))
                }
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        HistoryListView(
            model: model,
            rows: HistoryListRow.rows(for: model, calendar: calendar),
            state: HistoryListState(selected: model.selected, focusedID: model.focusedID,
                                    selecting: model.selecting, canMutate: model.canMutate),
            calendar: calendar,
            scrollID: model.scrollID,
            hourJump: hourJump,
            hourJumpRequest: hourJumpRequest,
            faviconLoader: model.faviconLoader,
            focusPending: model.pendingListFocus,
            showsContext: model.contextAnchor != nil,
            pinsDayHeaders: !compact,
            open: { visits, archives in beginOpen(visits: visits, archives: archives) }
        )
    }

    private func pageText(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title)
                .font(.system(size: 13))
                .lineLimit(1)
            Text(verbatim: detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .layoutPriority(1)
    }

    // MARK: Bars

    private var showsBottomBar: Bool { model.busy || model.selecting }

    /// Persistent mode controls sit on the results' bottom edge; only transient messages float.
    @ViewBuilder private var bottomBar: some View {
        if showsBottomBar {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 8) { bottomBarContent }
                    .padding(.horizontal, horizontalInset)
                    .frame(height: Metrics.bottomBarHeight)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder private var bottomBarContent: some View {
        if model.busy {
            ProgressView().controlSize(.small)
            Text(NSLocalizedString("history.selection.deleting", value: "Deleting…", comment: "History - Selection bar status while records are deleted")).font(.callout)
            Spacer(minLength: 8)
        } else {
            Text(verbatim: model.selected.isEmpty
                 ? NSLocalizedString("history.selection.prompt", value: "Select items", comment: "History - Selection bar title when nothing is selected")
                 : String.localizedStringWithFormat(NSLocalizedString("history.selection.count", value: "%lld Selected", comment: "History - Selection bar title; %lld is the number of selected records"), model.selected.count))
                .font(.callout.weight(.medium))
                .monospacedDigit()
            Spacer(minLength: 8)
            Group {
                Button(model.tab == .visits
                       ? NSLocalizedString("history.selection.open", value: "Open", comment: "History - Selection bar button opening the selected visits")
                       : NSLocalizedString("history.selection.restore", value: "Restore", comment: "History - Selection bar button restoring the selected archived tabs")) { beginOpen() }
                    .disabled(model.tab == .visits ? model.selected.isEmpty : !model.canRestoreSelected)
                Button(NSLocalizedString("history.menu.delete", value: "Delete…", comment: "History - Delete the selected record"), role: .destructive) { model.prepareDelete() }
                    .disabled(model.selected.isEmpty)
            }
            .disabled(model.loading)
        }
    }

    private var floatingBars: some View {
        VStack(spacing: 8) {
            if let message = model.message {
                FloatingBar {
                    Text(verbatim: message).lineLimit(2).font(.callout)
                    Button { model.message = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(RowIconButtonStyle()).accessibilityLabel(NSLocalizedString("history.message.dismiss", value: "Dismiss", comment: "History - Close the status message"))
                }
                .frame(maxWidth: 520)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if model.failedDeletion?.tab == model.tab || model.failedOpen != nil {
                FloatingBar {
                    if model.failedDeletion?.tab == model.tab {
                        Text(NSLocalizedString("history.deleteFailure.message", value: "Some items weren't deleted.", comment: "History - Status after a partially failed deletion")).font(.callout)
                        Button(NSLocalizedString("history.deleteFailure.review", value: "Review…", comment: "History - Show the records that weren't deleted")) { model.retryFailedDeletion() }
                    }
                    if model.failedOpen != nil {
                        Text(NSLocalizedString("history.openFailure.message", value: "Some pages didn't open.", comment: "History - Status after some pages failed to open or restore")).font(.callout)
                        Button(NSLocalizedString("history.openFailure.retry", value: "Try Again", comment: "History - Retry opening the pages that failed")) {
                            model.retryFailedOpen()
                            Task { await model.runOpenQueue() }
                        }
                    }
                }
            }
        }
        .padding(.bottom, showsBottomBar ? Metrics.bottomBarHeight + 16 : 16)
        .padding(.horizontal, horizontalInset)
        .animation(.snappy(duration: 0.2), value: model.message)
    }

    // MARK: Sheets

    /// Shown only when an archive's source Space is gone; other opens start right away.
    private var spaceChoice: Binding<HistoryOpenPlan?> {
        Binding(get: { model.pendingOpen.flatMap { $0.needsSpace ? $0 : nil } },
                set: { if $0 == nil { model.pendingOpen = nil } })
    }

    private var restoreSpaceSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: NSLocalizedString("history.restore.chooseSpaceTitle", value: "Choose a Space", comment: "History - Title of the sheet restoring archived tabs whose source Space was deleted"))
                .font(.headline)
            Text(verbatim: HistoryFailure.archiveSpaceMissing.localizedDescription)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker(NSLocalizedString("history.restore.destinationLabel", value: "Restore to", comment: "History - Picker label for the Space to restore archived tabs into"),
                   selection: $model.targetSpace) {
                Text(verbatim: NSLocalizedString("history.restore.destinationPlaceholder", value: "Choose a Space", comment: "History - Placeholder of the restore destination picker")).tag("")
                ForEach(model.restoreSpaces) { Text(verbatim: $0.name).tag($0.id) }
            }
            HStack {
                Spacer()
                Button(NSLocalizedString("history.restore.cancelButton", value: "Cancel", comment: "History - Close the restore destination sheet without restoring")) { model.pendingOpen = nil }.keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("history.restore.confirmButton", value: "Restore", comment: "History - Confirm restoring archived tabs into the chosen Space")) {
                    Task { await model.runOpenQueue() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.targetSpace.isEmpty)
            }
        }
        .padding(20).frame(width: 420)
    }

    private var receiptSheet: some View {
        ConfirmationSheet(
            title: "Operation Receipts",
            message: "Simulated results. No browser tabs or archives changed.",
            details: model.receipts,
            confirmTitle: "Done",
            destructive: false,
            confirm: { showReceipts = false },
            cancel: nil
        )
    }

    private var recentlyClosedSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Recently Closed").font(.headline)
            Text("Tabs you closed in this session. They come from session restore, not History.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HistoryRow(isSelected: false) { hovering in
                FaviconView()
                pageText("Cache design notes", detail: "example.com/cache")
                Spacer(minLength: 8)
                Button("Reopen") {
                    model.message = String(localized: "Reopened in the demo. No real tab changed.")
                    model.showRecent = false
                }
                .opacity(hovering ? 1 : 0.6)
            }
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack { Spacer(); Button("Done") { model.showRecent = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(20).frame(width: 420)
    }

    // MARK: Behavior

    private var isFirstContentReady: Bool {
        restricted || !model.enabled || model.hasLoadedResults || model.error != nil
    }

    private var showsList: Bool {
        model.error == nil && !model.isEmpty
    }

    private var hasActiveFilters: Bool {
        !model.filter.keyword.isEmpty || !model.filter.host.isEmpty || model.filter.range != .all || archiveFiltersActive
    }
    private var optionsActive: Bool {
        archiveFiltersActive || (model.tab == .visits && model.grouped)
    }
    private var archiveFiltersActive: Bool {
        model.tab == .archives && model.filter.source != .all
    }

    private var dateTitle: String {
        guard model.filter.range == .custom else { return rangeTitle(model.filter.range) }
        let style = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day()
        let start = model.filter.start.formatted(style)
        let end = model.filter.end.formatted(style)
        return calendar.isDate(model.filter.start, inSameDayAs: model.filter.end) ? start : "\(start) – \(end)"
    }

    private func rangeTitle(_ range: HistoryDateRange) -> String {
        switch range {
        case .all: return NSLocalizedString("history.dateRange.all", value: "Any Time", comment: "History - Date filter covering every date")
        case .today: return NSLocalizedString("history.dateRange.today", value: "Today", comment: "History - Date filter covering today")
        case .yesterday: return NSLocalizedString("history.dateRange.yesterday", value: "Yesterday", comment: "History - Date filter covering yesterday")
        case .week: return NSLocalizedString("history.dateRange.week", value: "Last 7 Days", comment: "History - Date filter covering the last 7 days")
        case .custom: return NSLocalizedString("history.dateRange.custom", value: "Custom", comment: "History - Date filter with a custom range")
        }
    }

    private var recentDays: [Date] {
        let today = calendar.startOfDay(for: Date())
        return (0..<Metrics.recentDayCount).compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
    }

    private var selectedDay: Date? {
        let today = calendar.startOfDay(for: Date())
        switch model.filter.range {
        case .today: return today
        case .yesterday: return calendar.date(byAdding: .day, value: -1, to: today)
        case .custom where calendar.isDate(model.filter.start, inSameDayAs: model.filter.end):
            return calendar.startOfDay(for: model.filter.start)
        default: return nil
        }
    }

    private var customRangeSelected: Bool {
        switch model.filter.range {
        case .all, .today, .yesterday: return false
        case .week: return true
        case .custom: return selectedDay.map { !recentDays.contains($0) } ?? true
        }
    }

    private func select(_ day: Date) {
        var filter = model.filter
        if calendar.isDateInToday(day) { filter.range = .today }
        else if calendar.isDateInYesterday(day) { filter.range = .yesterday }
        else { filter.range = .custom; filter.start = day; filter.end = day }
        hourJump = nil
        model.filter = filter
    }

    private func dayChipTitle(_ day: Date) -> String {
        if calendar.isDateInToday(day) { return NSLocalizedString("history.dayChip.today", value: "Today", comment: "History - Day chip title for today") }
        if calendar.isDateInYesterday(day) { return NSLocalizedString("history.dayChip.yesterday", value: "Yesterday", comment: "History - Day chip title for yesterday") }
        return day.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.abbreviated).day())
    }

    private func hourTitle(_ hour: Date) -> String {
        hour.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).hour(.defaultDigits(amPM: .abbreviated)))
    }

    private func displayURL(_ url: String) -> String {
        for prefix in ["https://", "http://"] where url.hasPrefix(prefix) {
            return String(url.dropFirst(prefix.count))
        }
        return url
    }

    private func hourStart(_ date: Date) -> Date {
        calendar.dateInterval(of: .hour, for: date)?.start ?? date
    }

    private var hourStarts: [Date] {
        let dates: [Date] = model.usesGroups ? model.groups.map(\.latest.date) : model.visits.map(\.date)
        var seen = Set<Date>()
        return dates.map(hourStart).filter { seen.insert($0).inserted }
    }

    private func endSelection() {
        model.selecting = false
        model.clearSelection()
    }

    private func beginOpen(visits: [HistoryVisit]? = nil, archives: [ArchivedHistoryTab]? = nil) {
        model.prepareOpen(visits: visits, archives: archives)
        Task { await model.runOpenQueue() }
    }
}

/// Visits before and after one visit, shown in a popover from the results list.
struct HistoryContextView: View {
    let model: NativeHistoryModel
    let open: ([HistoryVisit]) -> Void
    @State private var selection: String?
    @State private var hoveredID: String?

    private var calendar: Calendar { model.query?.calendar ?? .current }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(NSLocalizedString("history.context.title", value: "Visits Around This", comment: "History - Title of the sheet listing visits before and after one visit")).font(.headline)
                .padding(.horizontal, 18).padding(.top, 14)
            Text(NSLocalizedString("history.context.subtitle", value: "Ordered by time. Search and filters don't apply here.", comment: "History - Explains how the nearby visits sheet is ordered"))
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 18).padding(.top, 2).padding(.bottom, 8)
            if let error = model.contextError {
                HStack(spacing: 8) {
                    Text(verbatim: error).foregroundStyle(.secondary)
                    Button(NSLocalizedString("history.list.tryAgain", value: "Try Again", comment: "History - Retry a failed load")) { if let anchor = model.contextAnchor { Task { await model.showContext(anchor) } } }
                        .buttonStyle(.link)
                }
                .font(.callout).padding(.horizontal, 18)
            }
            Divider()
            ScrollViewReader { proxy in
                List(selection: $selection) {
                    if let context = model.context {
                        if context.before.next != nil { loadButton(NSLocalizedString("history.context.showEarlier", value: "Show Earlier", comment: "History - Load earlier visits in the nearby visits sheet"), before: true) }
                        ForEach(context.before.items.reversed()) { row($0, anchor: false) }
                        row(context.anchor, anchor: true)
                        ForEach(context.after.items) { row($0, anchor: false) }
                        if context.after.next != nil { loadButton(NSLocalizedString("history.context.showLater", value: "Show Later", comment: "History - Load later visits in the nearby visits sheet"), before: false) }
                    }
                    if model.contextLoading {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                            .selectionDisabled().listRowSeparator(.hidden)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: String.self) { ids in
                    if let visit = ids.first.flatMap(visit(withID:)) {
                        Button(NSLocalizedString("history.menu.openInNewTab", value: "Open in New Tab", comment: "History - Open a visited page in a new tab")) { open([visit]) }
                        Button(NSLocalizedString("history.menu.openInNewWindow", value: "Open in New Window", comment: "History - Open a visited page in a new window")) { model.openInNewWindow(visit) }
                            .disabled(!model.canMutate || !historyURLIsSafe(visit.url))
                        Button(NSLocalizedString("history.menu.copyLink", value: "Copy Link", comment: "History - Copy a page URL")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(visit.url, forType: .string)
                        }
                    }
                } primaryAction: { ids in
                    open(ids.compactMap(visit(withID:)))
                }
                .onAppear { revealAnchor(proxy) }
                .onChange(of: model.context?.anchor.id) { _, _ in revealAnchor(proxy) }
            }
        }
        .frame(width: 360, height: 420)
    }

    private func revealAnchor(_ proxy: ScrollViewProxy) {
        guard let id = model.context?.anchor.id else { return }
        selection = id
        proxy.scrollTo(id, anchor: .center)
    }

    private func visit(withID id: String) -> HistoryVisit? {
        guard let context = model.context else { return nil }
        if context.anchor.id == id { return context.anchor }
        return (context.before.items + context.after.items).first { $0.id == id }
    }

    private func loadButton(_ title: String, before: Bool) -> some View {
        Button(title) { Task { await model.moreContext(before: before) } }
            .buttonStyle(.link).font(.callout)
            .selectionDisabled().listRowSeparator(.hidden)
    }

    /// The anchor is selected when the popover opens and stays semibold after the selection moves.
    private func row(_ visit: HistoryVisit, anchor: Bool) -> some View {
        HStack(spacing: 8) {
            HistoryFaviconImage(loader: model.faviconLoader, visit: visit)
            Text(verbatim: visit.displayTitle).font(.system(size: 12, weight: anchor ? .semibold : .regular)).lineLimit(1)
            Spacer(minLength: 6)
            Text(verbatim: visit.date.formatted(Date.FormatStyle(date: .omitted, time: .shortened,
                                                                 calendar: calendar, timeZone: calendar.timeZone)))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredID = visit.id } else if hoveredID == visit.id { hoveredID = nil }
        }
        .listRowBackground(hoveredID == visit.id && selection != visit.id
            ? RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.06)).padding(.horizontal, 10)
            : nil)
        .listRowSeparator(.hidden)
        .help(visit.url)
        .tag(visit.id)
        .id(visit.id)
    }
}

private struct DelayedProgressView: View {
    @State private var visible = false

    var body: some View {
        ProgressView().controlSize(.small)
            .opacity(visible ? 1 : 0)
            .task {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                visible = true
            }
    }
}

/// Favicon from the page's Profile, with a globe until it loads.
private struct HistoryFaviconImage: View {
    let loader: HistoryFaviconLoader?
    let visit: HistoryVisit
    @State private var image: NSImage?
    @State private var cancel: (() -> Void)?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "globe").font(.system(size: 13)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
        .onAppear { cancel = loader?(visit.profileID, visit.url) { image = $0 } }
        .onDisappear { cancel?(); cancel = nil }
    }
}

/// List row with an unemphasized selection fill; hover is passed to the content, not drawn.
private struct HistoryRow<Content: View>: View {
    let isSelected: Bool
    var compact = false
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) { content(hovering) }
            .frame(minHeight: compact ? 20 : 30)
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 2 : 5)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: .unemphasizedSelectedContentBackgroundColor))
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// Fixtures carry no favicons; the real page uses the same favicon source as Bookmarks.
private struct FaviconView: View {
    var systemImage = "globe"

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

/// Transient message capsule; the only glass surface on the page.
private struct FloatingBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let bar = HStack(spacing: 10) { content }
            .controlSize(.regular)
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 7)
        if #available(macOS 26.0, *) {
            bar.glassEffect(.regular, in: .capsule)
        } else {
            bar.background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        }
    }
}

private struct RowIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowIconButton(configuration: configuration)
    }

    private struct RowIconButton: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(.quaternary.opacity(configuration.isPressed ? 1 : hovering ? 0.7 : 0)))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

private struct ConfirmationSheet: View {
    let title: String
    let message: String
    let details: [String]
    let confirmTitle: String
    let destructive: Bool
    let confirm: () -> Void
    let cancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: title).font(.headline)
            Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(details.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line).font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
            }
            .frame(height: 160)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Spacer()
                if let cancel { Button(NSLocalizedString("history.confirmation.cancelButton", value: "Cancel", comment: "History - Close a confirmation sheet without confirming"), action: cancel).keyboardShortcut(.cancelAction) }
                Button(role: destructive ? .destructive : nil, action: confirm) { Text(verbatim: confirmTitle) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 440)
    }
}

/// Keyword search with an optional website token. A URL or host typed as the whole text offers that token.
private struct HistorySearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var host: String
    let focus: Int
    let placeholder: String
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> HistoryTokenSearchField {
        let field = HistoryTokenSearchField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submitSearch)
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel(placeholder)
        field.removeToken = { [weak coordinator = context.coordinator] in coordinator?.removeToken() }
        context.coordinator.lastFocus = focus
        return field
    }

    func updateNSView(_ field: HistoryTokenSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.field = field
        if field.stringValue != text, !field.hasMarkedText { field.stringValue = text }
        if field.token != host { field.token = host; coordinator.updateSuggestion() }
        if coordinator.lastFocus != focus {
            coordinator.lastFocus = focus
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    static func dismantleNSView(_ field: HistoryTokenSearchField, coordinator: Coordinator) {
        coordinator.hideSuggestion()
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: HistorySearchField
        weak var field: HistoryTokenSearchField?
        var lastFocus = -1
        private var suggestion: HistorySuggestionPanel?

        init(_ parent: HistorySearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? HistoryTokenSearchField, !field.hasMarkedText else { return }
            self.field = field
            parent.text = field.stringValue
            updateSuggestion()
        }

        func controlTextDidEndEditing(_ notification: Notification) { hideSuggestion() }

        @objc func submitSearch(_ field: NSSearchField) {
            guard !((field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false) else { return }
            parent.text = field.stringValue
            if NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.keyCode == 36 { parent.submit() }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if let suggestion, suggestion.isVisible {
                switch selector {
                case #selector(NSResponder.moveDown(_:)): suggestion.isHighlighted = true; return true
                case #selector(NSResponder.moveUp(_:)): suggestion.isHighlighted = false; return true
                case #selector(NSResponder.insertNewline(_:)) where suggestion.isHighlighted: acceptSuggestion(); return true
                case #selector(NSResponder.cancelOperation(_:)): hideSuggestion(); return true
                default: break
                }
            }
            if selector == #selector(NSResponder.deleteBackward(_:)), !parent.host.isEmpty,
               textView.selectedRange() == NSRange(location: 0, length: 0) {
                removeToken()
                return true
            }
            return false
        }

        func updateSuggestion() {
            guard let field, field.currentEditor() != nil, !field.hasMarkedText,
                  let host = HistoryQuery.suggestedHost(field.stringValue), host != parent.host else {
                hideSuggestion()
                return
            }
            let panel = suggestion ?? HistorySuggestionPanel()
            suggestion = panel
            panel.accept = { [weak self] in self?.acceptSuggestion() }
            panel.show(host: host, below: field)
        }

        func hideSuggestion() { suggestion?.dismiss() }

        private func acceptSuggestion() {
            guard let field, let host = HistoryQuery.suggestedHost(field.stringValue) else { return }
            hideSuggestion()
            parent.host = host
            parent.text = ""
            field.stringValue = ""
            field.token = host
            field.window?.makeFirstResponder(field)
        }

        func removeToken() {
            guard let field else { return }
            parent.host = ""
            field.token = ""
            field.window?.makeFirstResponder(field)
            (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: 0))
            updateSuggestion()
        }
    }
}

private final class HistoryTokenSearchFieldCell: NSSearchFieldCell {
    var tokenWidth: CGFloat = 0

    /// Drawing uses `searchTextRect`; the field editor's frame comes from `drawingRect`.
    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        shifted(super.searchTextRect(forBounds: rect))
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        shifted(super.drawingRect(forBounds: rect))
    }

    private func shifted(_ rect: NSRect) -> NSRect {
        guard tokenWidth > 0 else { return rect }
        var textRect = rect
        let inset = tokenWidth + 4
        textRect.origin.x += inset
        textRect.size.width = max(0, textRect.width - inset)
        return textRect
    }
}

/// `NSSearchField` with a website token shown between the search icon and the text.
final class HistoryTokenSearchField: NSSearchField {
    var removeToken: (() -> Void)?
    var token = "" {
        didSet {
            guard token != oldValue else { return }
            chip.isHidden = token.isEmpty
            chip.title = token
            tokenCell?.tokenWidth = token.isEmpty ? 0 : chip.fittingWidth
            needsLayout = true
            needsDisplay = true
        }
    }
    var hasMarkedText: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() ?? false }

    private let chip = HistorySearchTokenView()
    private var restartedToken: String?
    private var tokenCell: HistoryTokenSearchFieldCell? { cell as? HistoryTokenSearchFieldCell }

    override class var cellClass: AnyClass? {
        get { HistoryTokenSearchFieldCell.self }
        set {}
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        chip.isHidden = true
        chip.remove = { [weak self] in self?.removeToken?() }
        addSubview(chip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        guard let tokenCell else { return }
        if !chip.isHidden {
            let searchButton = tokenCell.searchButtonRect(forBounds: bounds)
            let height: CGFloat = min(18, bounds.height - 4)
            chip.frame = NSRect(x: searchButton.maxX + 2, y: (bounds.height - height) / 2,
                                width: tokenCell.tokenWidth, height: height)
        }
        if restartedToken != token, let clip = currentEditor()?.superview,
           abs(clip.frame.minX - tokenCell.drawingRect(forBounds: bounds).minX) > 0.5 {
            restartedToken = token
            DispatchQueue.main.async { [weak self] in self?.restartEditing() }
        }
    }

    /// The field editor keeps the text frame it started with, so a token change restarts editing.
    private func restartEditing() {
        guard let editor = currentEditor() as? NSTextView, let window else { return }
        let selection = editor.selectedRange()
        guard window.makeFirstResponder(nil) else { return }
        window.makeFirstResponder(self)
        (currentEditor() as? NSTextView)?.setSelectedRange(selection)
    }
}

private final class HistorySearchTokenView: NSView {
    var remove: (() -> Void)?
    var title = "" { didSet { label.stringValue = title; setAccessibilityLabel(title); needsLayout = true } }
    var fittingWidth: CGFloat {
        label.sizeToFit()
        return 6 + 12 + 4 + label.frame.width + 2 + 14 + 3
    }

    private let icon = NSImageView(image: NSImage(systemSymbolName: "globe", accessibilityDescription: nil) ?? NSImage())
    private let label = NSTextField(labelWithString: "")
    private let close = NSButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        icon.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        close.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        close.contentTintColor = .tertiaryLabelColor
        close.target = self
        close.action = #selector(removeClicked)
        close.setAccessibilityLabel(NSLocalizedString("history.search.clearWebsiteFilter", value: "Clear Website Filter", comment: "History - Remove the website token from search"))
        [icon, label, close].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        let midY = bounds.midY
        icon.frame = NSRect(x: 6, y: midY - 6, width: 12, height: 12)
        label.sizeToFit()
        let labelWidth = max(0, bounds.width - 6 - 12 - 4 - 2 - 14 - 3)
        label.frame = NSRect(x: icon.frame.maxX + 4, y: midY - label.frame.height / 2, width: labelWidth, height: label.frame.height)
        close.frame = NSRect(x: bounds.width - 3 - 14, y: midY - 7, width: 14, height: 14)
    }

    @objc private func removeClicked() { remove?() }
}

/// One-row suggestion under the search field. It never becomes key, so typing continues in the field.
private final class HistorySuggestionPanel: NSPanel {
    var accept: (() -> Void)?
    var isHighlighted = false { didSet { row.isHighlighted = isHighlighted } }
    private let row = HistorySuggestionRow()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        let material = NSVisualEffectView()
        material.material = .menu
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 8
        material.layer?.masksToBounds = true
        contentView = material
        material.addSubview(row)
        row.accept = { [weak self] in self?.accept?() }
        row.hover = { [weak self] hovering in self?.isHighlighted = hovering }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(host: String, below field: NSView) {
        guard let window = field.window else { return }
        row.title = String.localizedStringWithFormat(NSLocalizedString("history.menu.showOnlyHost", value: "Show Only %@", comment: "History - Filter results to this website"), host)
        let fieldRect = window.convertToScreen(field.convert(field.bounds, to: nil))
        let size = NSSize(width: max(fieldRect.width, 220), height: 48)
        setFrame(NSRect(x: fieldRect.minX, y: fieldRect.minY - size.height - 4, width: size.width, height: size.height), display: false)
        row.frame = NSRect(x: 5, y: 5, width: size.width - 10, height: size.height - 10)
        if parent !== window {
            parent?.removeChildWindow(self)
            isHighlighted = false
            window.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
    }

    func dismiss() {
        guard isVisible || parent != nil else { return }
        parent?.removeChildWindow(self)
        orderOut(nil)
        isHighlighted = false
    }
}

private final class HistorySuggestionRow: NSView {
    var accept: (() -> Void)?
    var hover: ((Bool) -> Void)?
    var title = "" { didSet { label.stringValue = title; setAccessibilityLabel(title) } }
    var isHighlighted = false { didSet { needsDisplay = true; updateColors() } }

    private let icon = NSImageView(image: NSImage(systemSymbolName: "globe", accessibilityDescription: nil) ?? NSImage())
    private let label = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: NSLocalizedString("history.search.exactDomainHint", value: "Matches this exact domain.",
        comment: "History - Explains that the website filter suggestion doesn't include subdomains"))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.lineBreakMode = .byTruncatingTail
        [icon, label, detail].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp(detail.stringValue)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hover?(true) }
    override func mouseExited(with event: NSEvent) { hover?(false) }
    override func mouseUp(with event: NSEvent) { accept?() }
    override func accessibilityPerformPress() -> Bool { accept?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 8, y: bounds.midY - 7, width: 14, height: 14)
        label.sizeToFit()
        detail.sizeToFit()
        let textWidth = max(0, bounds.width - icon.frame.maxX - 14)
        let textTop = bounds.midY + (label.frame.height + detail.frame.height) / 2
        label.frame = NSRect(x: icon.frame.maxX + 6, y: textTop - label.frame.height,
                             width: textWidth, height: label.frame.height)
        detail.frame = NSRect(x: label.frame.minX, y: label.frame.minY - detail.frame.height,
                              width: textWidth, height: detail.frame.height)
    }

    private func updateColors() {
        let color: NSColor = isHighlighted ? .alternateSelectedControlTextColor : .labelColor
        label.textColor = color
        detail.textColor = isHighlighted ? color : .secondaryLabelColor
        icon.contentTintColor = isHighlighted ? color : .secondaryLabelColor
    }
}

private struct HistoryKeyboardHandler: NSViewRepresentable {
    let find: () -> Void
    let selectAll: () -> Void
    let escape: () -> Bool
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.find = find; view.selectAll = selectAll; view.escape = escape }
    final class Monitor: NSView {
        var find: (() -> Void)?
        var selectAll: (() -> Void)?
        var escape: (() -> Bool)?
        private var monitor: Any?
        private var clickMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitors()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, self.window?.attachedSheet == nil,
                      self.ownsLibraryShortcuts else { return event }
                let editing = self.window?.firstResponder is NSTextView
                if editing, let editor = self.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
                let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
                if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "f" { self.find?(); return nil }
                if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "a" && !editing { self.selectAll?(); return nil }
                if event.keyCode == 53 && self.escape?() == true { return nil }
                return event
            }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.endSearchEditing(for: event)
                return event
            }
        }

        /// A click elsewhere on this page ends search editing, as SwiftUI blank areas and scroll views don't take focus.
        private func endSearchEditing(for event: NSEvent) {
            guard let window, event.window === window, window.attachedSheet == nil,
                  let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                  let field = editor.delegate as? NSView, isOnPage(field) else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point),
                  !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) else { return }
            window.makeFirstResponder(nil)
        }

        /// Limits this to the History search field, not other fields in the browser window.
        private func isOnPage(_ view: NSView) -> Bool {
            bounds.contains(convert(view.bounds, from: view))
        }

        private func removeMonitors() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        }
    }
}

private struct HistoryClearSheet: View {
    let clear: (HistoryClearPeriod, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var period: HistoryClearPeriod = .lastHour
    @State private var includeSiteData = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(NSLocalizedString("history.clearHistory.title", value: "Clear History", comment: "History - Clear History sheet title")).font(.headline)
            Picker(selection: $period) {
                ForEach(HistoryClearPeriod.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: {
                Text(NSLocalizedString("history.clearHistory.timeRange", value: "Time range:", comment: "History - Clear History time range picker label"))
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $includeSiteData) {
                    Text(NSLocalizedString("history.clearHistory.includeSiteData", value: "Also clear cookies and cached files", comment: "History - Clear History option to clear site data and cache"))
                }
                Text(NSLocalizedString("history.clearHistory.includeSiteDataHint", value: "Signs you out of most sites.", comment: "History - Consequence of clearing cookies and site data"))
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.leading, 20)
            }
            HStack {
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text(NSLocalizedString("history.clearHistory.cancelButton", value: "Cancel", comment: "History - Cancel Clear History"))
                }
                .keyboardShortcut(.cancelAction)
                Button {
                    clear(period, includeSiteData)
                    dismiss()
                } label: {
                    Text(NSLocalizedString("history.clearHistory.confirmButton", value: "Clear History", comment: "History - Confirm Clear History"))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 380)
    }
}
