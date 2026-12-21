// Copyright 2026 Phinomenon Inc.
import AppKit
import SwiftUI

enum HistoryListStatus: Equatable {
    case more
    case loading
    case error(String)
}

enum HistoryListRow: Equatable {
    case day(Date)
    case hour(Date)
    case group(HistoryGroup, expanded: Bool)
    case visit(HistoryVisit, nested: Bool)
    case archive(ArchivedHistoryTab)
    case groupStatus(HistoryGroup, HistoryListStatus)
    case footer(HistoryListStatus)

    var id: String {
        switch self {
        case .day(let day): return "day-\(Int(day.timeIntervalSince1970))"
        case .hour(let hour): return "hour-\(Int(hour.timeIntervalSince1970))"
        case .group(let group, _): return "group-\(group.id)"
        case .visit(let visit, _): return visit.id
        case .archive(let item): return item.id
        case .groupStatus(let group, _): return "group-status-\(group.id)"
        case .footer: return "footer"
        }
    }

    /// The model ID this row focuses; nil for headers and status rows.
    var focusID: String? {
        switch self {
        case .group(let group, _): return group.id
        case .visit(let visit, _): return visit.id
        case .archive(let item): return item.id
        default: return nil
        }
    }

    /// The model ID a modifier click selects.
    var selectionID: String? {
        switch self {
        case .group(let group, _): return group.latest.id
        case .visit(let visit, _): return visit.id
        case .archive(let item): return item.id
        default: return nil
        }
    }

    @MainActor static func rows(for model: NativeHistoryModel, calendar: Calendar) -> [HistoryListRow] {
        var rows: [HistoryListRow] = []
        var currentDay: Date?
        var currentHour: Date?
        func headers(for date: Date, hours: Bool) {
            let day = calendar.startOfDay(for: date)
            if day != currentDay { rows.append(.day(day)); currentDay = day; currentHour = nil }
            guard hours else { return }
            let hour = calendar.dateInterval(of: .hour, for: date)?.start ?? date
            if hour != currentHour { rows.append(.hour(hour)); currentHour = hour }
        }
        if model.tab == .archives {
            for item in model.archives { headers(for: item.date, hours: false); rows.append(.archive(item)) }
        } else if model.usesGroups {
            for group in model.groups {
                headers(for: group.latest.date, hours: true)
                let expanded = model.expanded.contains(group.id)
                rows.append(.group(group, expanded: expanded))
                guard expanded else { continue }
                let page = model.groupPages[group.id]
                rows += (page?.items ?? []).map { .visit($0, nested: true) }
                if let error = model.groupErrors[group.id] { rows.append(.groupStatus(group, .error(error))) }
                else if model.groupLoading.contains(group.id) { rows.append(.groupStatus(group, .loading)) }
                else if page?.next != nil { rows.append(.groupStatus(group, .more)) }
            }
        } else {
            for visit in model.visits { headers(for: visit.date, hours: true); rows.append(.visit(visit, nested: false)) }
        }
        if let error = model.pageError { rows.append(.footer(.error(error))) }
        else if model.loadingMore { rows.append(.footer(.loading)) }
        else if model.next != nil { rows.append(.footer(.more)) }
        return rows
    }
}

struct HistoryListState: Equatable {
    var selected: Set<String>
    var focusedID: String?
    var selecting: Bool
    var canMutate: Bool
}

/// AppKit list for History and Archived Tabs. Day headers are floating group rows.
struct HistoryListView: NSViewRepresentable {
    let model: NativeHistoryModel
    let rows: [HistoryListRow]
    let state: HistoryListState
    let calendar: Calendar
    let scrollID: String?
    let hourJump: Date?
    let hourJumpRequest: Int
    let faviconLoader: HistoryFaviconLoader?
    let focusPending: Bool
    let showsContext: Bool
    /// Off in a sidebar, whose backdrop a pinned header could not paint over the rows under it.
    var pinsDayHeaders = true
    let open: (_ visits: [HistoryVisit]?, _ archives: [ArchivedHistoryTab]?) -> Void

    func makeCoordinator() -> HistoryListController { HistoryListController() }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.parent = self
        return context.coordinator.makeScrollView()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let controller = context.coordinator
        controller.parent = self
        controller.apply(rows: rows, state: state)
        controller.restoreScroll(to: scrollID)
        controller.jump(to: hourJump, request: hourJumpRequest)
        if focusPending { controller.takePendingFocus() }
        controller.updateContext(showing: showsContext)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: HistoryListController) {
        coordinator.tearDown()
    }
}

private enum HistoryListMetrics {
    /// Added to the inset table's own cell padding so content lines up with the page's 24pt margin.
    static let innerInset: CGFloat = 7
    static let bottomInset: CGFloat = 16

    static func height(of row: HistoryListRow) -> CGFloat {
        switch row {
        case .day: return 46
        case .hour: return 26
        case .group, .visit: return 30
        case .archive: return 42
        case .groupStatus: return 28
        case .footer: return 48
        }
    }
}

@MainActor
final class HistoryListController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSPopoverDelegate {
    var parent: HistoryListView?
    private(set) var rows: [HistoryListRow] = []
    private var state = HistoryListState(selected: [], focusedID: nil, selecting: false, canMutate: false)
    private weak var scrollView: NSScrollView?
    private weak var tableView: HistoryTableView?
    private var lastScrollID: String?
    private var pendingScrollID: String?
    private var lastJumpRequest = 0
    private var syncingSelection = false
    private var contextPopover: NSPopover?
    private var showedContext = false
    private var menuLocation: NSPoint?
    private var scrollSync: DispatchWorkItem?
    private var boundsObserver: NSObjectProtocol?

    private var model: NativeHistoryModel? { parent?.model }
    private var calendar: Calendar { parent?.calendar ?? .current }

    // MARK: Setup

    func makeScrollView() -> NSScrollView {
        let table = HistoryTableView()
        table.controller = self
        table.headerView = nil
        table.style = .inset
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = true
        table.floatsGroupRows = parent?.pinsDayHeaders ?? true
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(rowDoubleClicked)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        table.setAccessibilityIdentifier("nativeHistory.results")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: HistoryListMetrics.bottomInset, right: 0)
        scroll.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
        }
        scrollView = scroll
        tableView = table
        return scroll
    }

    func tearDown() {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        scrollSync?.cancel()
        closeContextPopover()
    }

    // MARK: Updates

    func apply(rows newRows: [HistoryListRow], state newState: HistoryListState) {
        guard let tableView else { return }
        let stateChanged = newState != state
        state = newState
        syncingSelection = true
        defer { syncingSelection = false }
        if newRows != rows {
            let oldRows = rows
            rows = newRows
            update(tableView, from: oldRows)
        } else if stateChanged {
            refreshVisibleRows()
        }
        syncSelection()
    }

    /// Model-driven changes (Select All, reloads, Escape) reach the table here; user clicks and keys
    /// go the other way through `tableViewSelectionDidChange`.
    private func syncSelection() {
        guard let tableView else { return }
        let indexes = IndexSet(rows.indices.filter { isHighlighted(rows[$0]) })
        guard indexes != tableView.selectedRowIndexes else { return }
        tableView.selectRowIndexes(indexes, byExtendingSelection: false)
    }

    private func update(_ tableView: NSTableView, from oldRows: [HistoryListRow]) {
        let oldIDs = oldRows.map(\.id)
        let newIDs = rows.map(\.id)
        if oldIDs == newIDs {
            let changed = IndexSet(rows.indices.filter { rows[$0] != oldRows[$0] })
            tableView.reloadData(forRowIndexes: changed, columnIndexes: [0])
            refreshVisibleRows()
            return
        }
        // Expanding, collapsing and paging keep the first row; a new query replaces the list.
        guard let first = oldIDs.first, first == newIDs.first else {
            tableView.reloadData()
            return
        }
        let difference = newIDs.difference(from: oldIDs)
        var removals = IndexSet()
        var insertions = IndexSet()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removals.insert(offset)
            case .insert(let offset, _, _): insertions.insert(offset)
            }
        }
        let animation: NSTableView.AnimationOptions =
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? [] : [.effectFade, .slideDown]
        tableView.beginUpdates()
        tableView.removeRows(at: removals, withAnimation: animation)
        tableView.insertRows(at: insertions, withAnimation: animation)
        tableView.endUpdates()
        let oldByID = Dictionary(oldRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = IndexSet(rows.indices.filter { index in
            guard let old = oldByID[rows[index].id] else { return false }
            return old != rows[index]
        })
        if !changed.isEmpty { tableView.reloadData(forRowIndexes: changed, columnIndexes: [0]) }
        refreshVisibleRows()
    }

    private func refreshVisibleRows() {
        tableView?.enumerateAvailableRowViews { rowView, row in
            guard row < rows.count else { return }
            (rowView.view(atColumn: 0) as? HistoryItemCellView).map { configure($0, row: rows[row]) }
        }
    }

    /// Focuses the list for a page open, unless the user has started typing in the search field.
    func takePendingFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let model, model.pendingListFocus, let tableView, let window = tableView.window else { return }
            model.pendingListFocus = false
            if let editor = window.firstResponder as? NSTextView, (editor.delegate as? NSView) is HistoryTokenSearchField { return }
            window.makeFirstResponder(tableView)
        }
    }

    func restoreScroll(to id: String?) {
        if id != lastScrollID {
            lastScrollID = id
            pendingScrollID = id
            // The list stays mounted across filter changes, which start at the top.
            if id == nil { scroll(toY: 0, animated: false) }
        }
        guard let pending = pendingScrollID, let tableView else { return }
        guard let row = rows.firstIndex(where: { $0.focusID == pending }) else { return }
        pendingScrollID = nil
        // Put the row, with its hour header, at the top below the pinned day header.
        var first = row
        if row > 0, case .hour = rows[row - 1] { first = row - 1 }
        scroll(toY: tableView.rect(ofRow: first).minY - HistoryListMetrics.height(of: .day(Date())), animated: false)
    }

    func jump(to hour: Date?, request: Int) {
        guard request != lastJumpRequest, let hour, let tableView else { return }
        guard let row = rows.firstIndex(of: .hour(hour)) else { return }
        lastJumpRequest = request
        scroll(toY: tableView.rect(ofRow: row).minY - HistoryListMetrics.height(of: .day(hour)),
               animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func scroll(toY target: CGFloat, animated: Bool) {
        guard let tableView, let scrollView else { return }
        let clip = scrollView.contentView
        let maxY = max(0, tableView.frame.height + HistoryListMetrics.bottomInset - clip.bounds.height)
        let origin = NSPoint(x: 0, y: min(max(0, target), maxY))
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                clip.animator().setBoundsOrigin(origin)
            } completionHandler: {
                scrollView.reflectScrolledClipView(clip)
            }
        } else {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    private func scrolled() {
        guard let tableView, let model else { return }
        let visible = tableView.visibleRect
        if visible.maxY > tableView.bounds.height - 320, model.next != nil, !model.loadingMore,
           !model.loading, model.pageError == nil {
            Task { await model.loadMore() }
        }
        scrollSync?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.syncTopRow() } }
        scrollSync = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Records the top row so switching tabs can restore the position.
    private func syncTopRow() {
        guard pendingScrollID == nil, let tableView, let model else { return }
        var visible = tableView.visibleRect
        var id: String?
        if visible.minY > 0 {
            // Skip the rows under the pinned day header.
            let header = HistoryListMetrics.height(of: .day(Date()))
            visible.origin.y += header
            visible.size.height = max(0, visible.height - header)
            let range = tableView.rows(in: visible)
            guard range.length > 0 else { return }
            id = rows[range.location..<min(rows.count, range.location + range.length)].lazy.compactMap(\.focusID).first
        }
        guard id != model.scrollID else { return }
        lastScrollID = id
        model.scrollID = id
    }

    // MARK: Data source and delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        HistoryListMetrics.height(of: rows[row])
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .day = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows[row].selectionID != nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection, let tableView, let model else { return }
        var indexes = tableView.selectedRowIndexes
        let last = tableView.selectedRow
        // Multi-selection acts on individual visits, so a grouped list keeps a single selection.
        if indexes.count > 1, model.usesGroups {
            indexes = last >= 0 ? [last] : []
            syncingSelection = true
            tableView.selectRowIndexes(indexes, byExtendingSelection: false)
            syncingSelection = false
        }
        model.setSelection(indexes.compactMap { rows[$0].selectionID },
                           focusedID: last >= 0 ? rows[last].focusID : nil)
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if case .day = rows[row] {
            return tableView.makeView(withIdentifier: HistoryDayRowView.identifier, owner: nil) as? HistoryDayRowView
                ?? HistoryDayRowView(coversRows: parent?.pinsDayHeaders ?? true)
        }
        return nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .day(let day):
            let cell = reuse(HistoryDayCellView.self, in: tableView)
            let (title, subtitle) = dayTitles(day)
            cell.configure(title: title, subtitle: subtitle)
            return cell
        case .hour(let hour):
            let cell = reuse(HistoryHourCellView.self, in: tableView)
            cell.configure(title: hourTitle(hour))
            return cell
        case .groupStatus(let group, let status):
            let cell = reuse(HistoryStatusCellView.self, in: tableView)
            cell.configure(status: status, moreTitle: NSLocalizedString("history.list.showEarlierVisits", value: "Show Earlier Visits", comment: "History - Load more visits of an expanded page"),
                           indent: 36) { [weak self] in
                guard let model = self?.model else { return }
                Task { await model.loadGroup(group) }
            }
            return cell
        case .footer(let status):
            let cell = reuse(HistoryStatusCellView.self, in: tableView)
            cell.configure(status: status, moreTitle: NSLocalizedString("history.list.showMore", value: "Show More", comment: "History - Load the next page of results"),
                           indent: nil) { [weak self] in
                guard let model = self?.model else { return }
                Task { await model.loadMore() }
            }
            return cell
        case .group, .visit, .archive:
            let cell = reuse(HistoryItemCellView.self, in: tableView)
            cell.controller = self
            configure(cell, row: rows[row])
            return cell
        }
    }

    private func reuse<Cell: NSView & HistoryReusableCell>(_ type: Cell.Type, in tableView: NSTableView) -> Cell {
        if let cell = tableView.makeView(withIdentifier: Cell.identifier, owner: nil) as? Cell { return cell }
        let cell = Cell(frame: .zero)
        cell.identifier = Cell.identifier
        return cell
    }

    private func isHighlighted(_ row: HistoryListRow) -> Bool {
        guard let focusID = row.focusID else { return false }
        if state.selecting { return row.selectionID.map(state.selected.contains) ?? false }
        return state.focusedID == focusID
    }

    private func configure(_ cell: HistoryItemCellView, row: HistoryListRow) {
        var config = HistoryItemCellView.Config()
        config.rowID = row.id
        switch row {
        case .group(let group, let expanded):
            let visit = group.latest
            config.symbol = "globe"
            config.favicons = [.init(profileID: visit.profileID, url: visit.url)]
            config.title = visit.displayTitle
            config.detail = siteText(visit)
            config.inlineDetail = true
            config.time = timeTitle(visit.date)
            config.tooltip = visit.url
            if group.count > 1 { config.disclosure = (group.count, expanded) }
            config.accessibilityLabel = "\(visit.displayTitle), \(String.localizedStringWithFormat(NSLocalizedString("history.list.visitCount", value: "%lld visits", comment: "History - Number of visits in a collapsed page row"), group.count))"
        case .visit(let visit, let nested):
            config.compact = nested
            config.symbol = nested ? nil : "globe"
            config.favicons = nested ? [] : [.init(profileID: visit.profileID, url: visit.url)]
            config.indent = nested ? 26 : 0
            config.title = nested ? nil : visit.displayTitle
            config.detail = nested ? displayURL(visit.url) : siteText(visit)
            config.inlineDetail = !nested
            config.time = timeTitle(visit.date)
            config.tooltip = visit.url
            config.accessibilityLabel = nested ? displayURL(visit.url) : visit.displayTitle
        case .archive(let item):
            config.symbol = item.isSplit ? "rectangle.split.2x1" : "globe"
            config.favicons = item.members.map { .init(profileID: item.profileID, url: $0.url) }
            config.title = item.members.map(\.title).joined(separator: "  |  ")
            config.detail = item.members.compactMap { historyURLHost($0.url) }.joined(separator: "  |  ")
            config.time = timeTitle(item.date)
            config.warning = !item.sourceAvailable
            config.tooltip = item.members.map(\.url).joined(separator: "\n")
            config.accessibilityLabel = config.title ?? ""
        default:
            break
        }
        cell.config = config
    }

    // MARK: Actions

    func row(withID id: String) -> HistoryListRow? { rows.first { $0.id == id } }

    func toggleDisclosure(rowID: String) {
        guard let model, case .group(let group, _)? = row(withID: rowID) else { return }
        Task { await model.expand(group) }
    }

    @objc private func rowDoubleClicked() {
        guard let tableView, tableView.clickedRow >= 0, tableView.clickedRow < rows.count else { return }
        let row = rows[tableView.clickedRow]
        switch row {
        case .visit(_, false), .archive: if state.selecting { return }
        default: break
        }
        switch row {
        case .group(let group, _): model?.openInCurrentTab(group.latest)
        case .visit(let visit, _): model?.openInCurrentTab(visit)
        default: open(row)
        }
    }

    private func open(_ row: HistoryListRow) {
        switch row {
        case .group(let group, _): parent?.open([group.latest], nil)
        case .visit(let visit, _): parent?.open([visit], nil)
        case .archive(let item): parent?.open(nil, [item])
        default: break
        }
    }

    func setFocusedExpanded(_ expanded: Bool) {
        guard let model, let row = rows.first(where: { $0.focusID == model.focusedID && $0.focusID != nil }),
              case .group(let group, let isExpanded) = row, isExpanded != expanded else { return }
        Task { await model.expand(group) }
    }

    func activateFocused() {
        guard let model, model.allowsFocusedActivation,
              let row = rows.first(where: { $0.focusID != nil && $0.focusID == model.focusedID }) else { return }
        open(row)
    }

    func deleteFocusedOrSelected() {
        guard let model else { return }
        if model.selecting { model.prepareDelete(); return }
        guard let row = rows.first(where: { $0.focusID != nil && $0.focusID == model.focusedID }) else { return }
        switch row {
        case .group(let group, _): if group.count == 1 { model.prepareDelete(ids: [group.latest.id]) }
        case .visit(let visit, _): model.prepareDelete(ids: [visit.id])
        case .archive(let item): model.prepareDelete(ids: [item.id])
        default: break
        }
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let tableView, tableView.clickedRow >= 0, tableView.clickedRow < rows.count else { return }
        menuLocation = NSApp.currentEvent.map { tableView.convert($0.locationInWindow, from: nil) }
        fill(menu, for: rows[tableView.clickedRow])
    }

    private func fill(_ menu: NSMenu, for row: HistoryListRow) {
        guard let model else { return }
        menu.autoenablesItems = false
        let canMutate = state.canMutate
        func add(_ title: String, enabled: Bool = true, _ handler: @escaping () -> Void) {
            let item = HistoryMenuAction.item(title: title, handler: handler)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        if state.selecting, state.selected.count > 1, let id = row.selectionID, state.selected.contains(id) {
            let count = state.selected.count
            if model.tab == .visits {
                add(String.localizedStringWithFormat(NSLocalizedString("history.menu.openSelectedInNewTabs", value: "Open %lld in New Tabs", comment: "History - Open the selected visits in new tabs"), count),
                    enabled: canMutate) { [weak self] in self?.parent?.open(nil, nil) }
                add(String.localizedStringWithFormat(NSLocalizedString("history.menu.openSelectedInNewWindow", value: "Open %lld in New Window", comment: "History - Open the selected visits in one new window"), count),
                    enabled: canMutate) { model.openSelectedInNewWindow() }
            } else {
                add(NSLocalizedString("history.menu.restore", value: "Restore", comment: "History - Restore an archived tab"),
                    enabled: canMutate && model.canRestoreSelected) { [weak self] in
                    self?.parent?.open(nil, nil)
                }
            }
            menu.addItem(.separator())
            add(NSLocalizedString("history.menu.delete", value: "Delete…", comment: "History - Delete the selected record"), enabled: canMutate) { model.prepareDelete() }
            return
        }
        switch row {
        case .group(let group, _):
            addVisitItems(group.latest, group: group, model: model, canMutate: canMutate, add: add, menu: menu)
        case .visit(let visit, _):
            addVisitItems(visit, group: nil, model: model, canMutate: canMutate, add: add, menu: menu)
        case .archive(let item):
            add(NSLocalizedString("history.menu.restore", value: "Restore", comment: "History - Restore an archived tab"), enabled: canMutate) { [weak self] in self?.open(row) }
            add(NSLocalizedString("history.menu.copyLink", value: "Copy Link", comment: "History - Copy a page URL")) { Self.copy(item.members.map(\.url).joined(separator: "\n")) }
            menu.addItem(.separator())
            add(NSLocalizedString("history.menu.delete", value: "Delete…", comment: "History - Delete the selected record"), enabled: canMutate) { model.prepareDelete(ids: [item.id]) }
        default:
            break
        }
    }

    private func addVisitItems(_ visit: HistoryVisit, group: HistoryGroup?, model: NativeHistoryModel, canMutate: Bool,
                               add: (String, Bool, @escaping () -> Void) -> Void, menu: NSMenu) {
        add(NSLocalizedString("history.menu.openInNewTab", value: "Open in New Tab", comment: "History - Open a visited page in a new tab"), canMutate) { [weak self] in
            self?.parent?.open([visit], nil)
        }
        add(NSLocalizedString("history.menu.openInNewWindow", value: "Open in New Window", comment: "History - Open a visited page in a new window"),
            canMutate && historyURLIsSafe(visit.url)) {
            model.openInNewWindow(visit)
        }
        add(NSLocalizedString("history.menu.copyLink", value: "Copy Link", comment: "History - Copy a page URL"), true) { Self.copy(visit.url) }
        menu.addItem(.separator())
        let rowIndex = tableView?.clickedRow ?? -1
        add(NSLocalizedString("history.menu.showVisitsAround", value: "Show Visits Around This", comment: "History - Show visits before and after this one"), true) {
            [weak self] in self?.showContext(for: visit, row: rowIndex)
        }
        if !visit.host.isEmpty {
            add(String.localizedStringWithFormat(NSLocalizedString("history.menu.showOnlyHost", value: "Show Only %@", comment: "History - Filter results to this website"), visit.host), true) {
                model.filter.host = visit.host
            }
        }
        if let group, group.count > 1 {
            let title = model.expanded.contains(group.id)
                ? NSLocalizedString("history.menu.hideVisits", value: "Hide Visits", comment: "History - Collapse a page's repeated visits")
                : String.localizedStringWithFormat(NSLocalizedString("history.menu.showAllVisits", value: "Show All %lld Visits", comment: "History - Expand a page's repeated visits"), group.count)
            add(title, true) { Task { await model.expand(group) } }
        } else {
            menu.addItem(.separator())
            add(NSLocalizedString("history.menu.delete", value: "Delete…", comment: "History - Delete the selected record"), canMutate) {
                model.prepareDelete(ids: [visit.id])
            }
        }
    }

    // MARK: Context popover

    /// Shows the visits around `visit` in a transient popover pointing at where the row was right-clicked.
    private func showContext(for visit: HistoryVisit, row: Int) {
        guard let model, let tableView, row >= 0, row < tableView.numberOfRows else { return }
        closeContextPopover()
        let rowRect = tableView.rect(ofRow: row)
        let x = menuLocation.map { min(max($0.x, rowRect.minX), rowRect.maxX) } ?? rowRect.midX
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: HistoryContextView(model: model) { [weak self] visits in
            self?.parent?.open(visits, nil)
        })
        popover.show(relativeTo: NSRect(x: x, y: rowRect.minY, width: 1, height: rowRect.height),
                     of: tableView, preferredEdge: .maxX)
        contextPopover = popover
        Task { await model.showContext(visit) }
    }

    /// Closes the popover when the model ends the context, e.g. Escape on the page. The popover opens
    /// before the model loads, so only a change from showing to not showing closes it.
    func updateContext(showing: Bool) {
        if showedContext && !showing { closeContextPopover() }
        showedContext = showing
    }

    func closeContextPopover() {
        guard let popover = contextPopover else { return }
        contextPopover = nil
        popover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === contextPopover else { return }
        contextPopover = nil
        model?.closeContext()
    }

    private static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    // MARK: Formatting

    private func dayTitles(_ day: Date) -> (String, String) {
        let date = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.wide).day()
        let full = calendar.component(.year, from: day) == calendar.component(.year, from: Date()) ? date : date.year()
        let weekday = day.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
        if calendar.isDateInToday(day) {
            return (NSLocalizedString("history.list.today", value: "Today", comment: "History - Day header for today"), "\(weekday), \(day.formatted(full))")
        }
        if calendar.isDateInYesterday(day) {
            return (NSLocalizedString("history.list.yesterday", value: "Yesterday", comment: "History - Day header for yesterday"), "\(weekday), \(day.formatted(full))")
        }
        return (weekday, day.formatted(full))
    }

    private func hourTitle(_ hour: Date) -> String {
        hour.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).hour(.defaultDigits(amPM: .abbreviated)))
    }

    private func timeTitle(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
    }

    /// The site shown after a title; the full URL stays in the tooltip.
    private func siteText(_ visit: HistoryVisit) -> String {
        visit.host.isEmpty ? displayURL(visit.url) : visit.host
    }

    private func displayURL(_ url: String) -> String {
        for prefix in ["https://", "http://"] where url.hasPrefix(prefix) { return String(url.dropFirst(prefix.count)) }
        return url
    }
}

// MARK: - Table

final class HistoryTableView: NSTableView {
    weak var controller: HistoryListController?

    override func keyDown(with event: NSEvent) {
        guard let controller else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control])
        guard flags.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 124: controller.setFocusedExpanded(true)
        case 123: controller.setFocusedExpanded(false)
        case 36, 76: controller.activateFocused()
        case 51, 117: controller.deleteFocusedOrSelected()
        default: super.keyDown(with: event)
        }
    }
}

/// Menu item target running a closure. AppKit copies menu items through `init(title:action:keyEquivalent:)`,
/// so a plain `NSMenuItem` keeps this target alive in `representedObject` instead of subclassing.
private final class HistoryMenuAction: NSObject {
    private let handler: () -> Void

    private init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    static func item(title: String, handler: @escaping () -> Void) -> NSMenuItem {
        let action = HistoryMenuAction(handler: handler)
        let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        return item
    }

    @objc private func run() { handler() }
}

// MARK: - Row views

/// Day header. Pinned, it covers the rows scrolling under it in the page's own background; AppKit draws its
/// bottom separator.
final class HistoryDayRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("historyDayRow")

    init(coversRows: Bool) {
        super.init(frame: .zero)
        identifier = Self.identifier
        wantsLayer = true
        #if !HISTORY_MOCK_HARNESS
        if coversRows { phiLayer?.setBackgroundColor(.extensionSurfaceBackground) }
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}
}

// MARK: - Cells

protocol HistoryReusableCell: NSView {
    static var identifier: NSUserInterfaceItemIdentifier { get }
    init(frame frameRect: NSRect)
}

private func historyLabel(size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let label = NSTextField(labelWithString: "")
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.cell?.truncatesLastVisibleLine = true
    return label
}

final class HistoryDayCellView: NSTableCellView, HistoryReusableCell {
    static let identifier = NSUserInterfaceItemIdentifier("historyDay")
    private let title = historyLabel(size: 17, weight: .bold)
    private let subtitle = historyLabel(size: 13, color: .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(title)
        addSubview(subtitle)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(title: String, subtitle: String) {
        self.title.stringValue = title
        self.subtitle.stringValue = subtitle
        setAccessibilityLabel("\(title), \(subtitle)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let content = bounds
        let x = content.minX + HistoryListMetrics.innerInset
        let baseline = bounds.height - 10
        title.sizeToFit()
        let titleHeight = title.frame.height
        title.frame = NSRect(x: x, y: baseline - titleHeight, width: min(title.frame.width, content.width / 2), height: titleHeight)
        subtitle.sizeToFit()
        let subtitleHeight = subtitle.frame.height
        let subtitleX = title.frame.maxX + 8
        subtitle.frame = NSRect(x: subtitleX, y: baseline - subtitleHeight - 1,
                                width: max(0, content.maxX - subtitleX - HistoryListMetrics.innerInset), height: subtitleHeight)
    }
}

final class HistoryHourCellView: NSTableCellView, HistoryReusableCell {
    static let identifier = NSUserInterfaceItemIdentifier("historyHour")
    private let title = historyLabel(size: 11, weight: .semibold, color: .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(title)
        title.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(title: String) {
        self.title.stringValue = title
        setAccessibilityLabel(title)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let content = bounds
        title.sizeToFit()
        title.frame.origin = NSPoint(x: content.minX + HistoryListMetrics.innerInset, y: bounds.height - title.frame.height - 4)
    }
}

final class HistoryStatusCellView: NSTableCellView, HistoryReusableCell {
    static let identifier = NSUserInterfaceItemIdentifier("historyStatus")
    private let button = NSButton(title: "", target: nil, action: nil)
    private let message = historyLabel(size: 12, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private var indent: CGFloat?
    private var action: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.isBordered = false
        button.target = self
        button.action = #selector(run)
        button.contentTintColor = .linkColor
        button.font = .systemFont(ofSize: 12)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        [message, button, spinner].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(status: HistoryListStatus, moreTitle: String, indent: CGFloat?, action: @escaping () -> Void) {
        self.indent = indent
        self.action = action
        switch status {
        case .more:
            message.isHidden = true
            button.isHidden = false
            button.title = moreTitle
            spinner.stopAnimation(nil)
        case .loading:
            message.isHidden = true
            button.isHidden = true
            spinner.startAnimation(nil)
        case .error(let text):
            message.isHidden = false
            message.stringValue = text
            button.isHidden = false
            button.title = NSLocalizedString("history.list.tryAgain", value: "Try Again", comment: "History - Retry a failed load")
            spinner.stopAnimation(nil)
        }
        needsLayout = true
    }

    @objc private func run() { action?() }

    override func layout() {
        super.layout()
        let content = bounds
        let midY = bounds.midY
        button.sizeToFit()
        spinner.sizeToFit()
        let messageWidth = message.isHidden ? 0 : min(message.intrinsicContentSize.width, content.width * 0.6)
        let buttonWidth = button.isHidden ? 0 : button.frame.width
        let total = messageWidth + (messageWidth > 0 && buttonWidth > 0 ? 8 : 0) + buttonWidth
        var x: CGFloat
        if let indent { x = content.minX + HistoryListMetrics.innerInset + indent }
        else { x = content.midX - max(total, spinner.frame.width) / 2 }
        spinner.frame.origin = NSPoint(x: x, y: midY - spinner.frame.height / 2)
        if messageWidth > 0 {
            message.frame = NSRect(x: x, y: midY - 8, width: messageWidth, height: 16)
            x += messageWidth + 8
        }
        button.frame.origin = NSPoint(x: x, y: midY - button.frame.height / 2)
    }
}

final class HistoryItemCellView: NSTableCellView, HistoryReusableCell {
    struct Favicon: Equatable {
        let profileID: String
        let url: String
    }

    struct Config: Equatable {
        var rowID = ""
        /// Two or more are drawn as one split tile.
        var favicons: [Favicon] = []
        var compact = false
        /// Shows the detail on the title's line instead of below it.
        var inlineDetail = false
        var indent: CGFloat = 0
        var symbol: String?
        var title: String?
        var detail = ""
        var time = ""
        var disclosure: (count: Int, expanded: Bool)?
        var warning = false
        var tooltip = ""
        var accessibilityLabel = ""

        static func == (lhs: Config, rhs: Config) -> Bool {
            lhs.rowID == rhs.rowID && lhs.favicons == rhs.favicons
                && lhs.compact == rhs.compact && lhs.inlineDetail == rhs.inlineDetail && lhs.indent == rhs.indent && lhs.symbol == rhs.symbol
                && lhs.title == rhs.title && lhs.detail == rhs.detail && lhs.time == rhs.time
                && lhs.disclosure?.count == rhs.disclosure?.count && lhs.disclosure?.expanded == rhs.disclosure?.expanded
                && lhs.warning == rhs.warning && lhs.tooltip == rhs.tooltip && lhs.accessibilityLabel == rhs.accessibilityLabel
        }
    }

    static let identifier = NSUserInterfaceItemIdentifier("historyItem")
    weak var controller: HistoryListController?
    var config = Config() {
        didSet {
            guard config != oldValue else { return }
            if config.favicons != oldValue.favicons || config.symbol != oldValue.symbol { loadFavicon() }
            apply()
        }
    }
    private var cancelFavicon: (() -> Void)?

    private let icon = NSImageView()
    private let splitIcon = HistorySplitFaviconView()
    private let title = historyLabel(size: 13)
    private let detail = historyLabel(size: 11, color: .secondaryLabelColor)
    private let disclosure = NSButton(title: "", target: nil, action: nil)
    private let warning = NSImageView()
    private let time = historyLabel(size: 11, color: .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        icon.imageScaling = .scaleProportionallyUpOrDown
        detail.lineBreakMode = .byTruncatingMiddle
        time.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        time.alignment = .right
        disclosure.isBordered = false
        disclosure.font = .systemFont(ofSize: 11)
        disclosure.contentTintColor = .secondaryLabelColor
        disclosure.imagePosition = .imageTrailing
        disclosure.target = self
        disclosure.action = #selector(disclosureClicked)
        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        warning.contentTintColor = .systemOrange
        warning.toolTip = NSLocalizedString("history.archive.profileUnavailable", value: "The source Profile is unavailable", comment: "History - Archived tab whose Profile is missing")
        [icon, splitIcon, title, detail, disclosure, warning, time].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            for case let control as NSControl in subviews { control.cell?.backgroundStyle = backgroundStyle }
            let tint: NSColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            icon.contentTintColor = tint
            disclosure.contentTintColor = tint
        }
    }

    private func apply() {
        icon.isHidden = config.symbol == nil || isSplit
        splitIcon.isHidden = config.symbol == nil || !isSplit
        title.isHidden = config.title == nil
        title.stringValue = config.title ?? ""
        detail.stringValue = config.detail
        detail.font = .systemFont(ofSize: config.inlineDetail ? 13 : config.title == nil ? 12 : 11)
        detail.textColor = config.title == nil ? .secondaryLabelColor : .tertiaryLabelColor
        time.stringValue = config.time
        warning.isHidden = !config.warning
        if let disclosure = config.disclosure {
            self.disclosure.isHidden = false
            self.disclosure.title = String.localizedStringWithFormat(NSLocalizedString("history.list.visitCount", value: "%lld visits", comment: "History - Number of visits in a collapsed page row"), disclosure.count)
            self.disclosure.image = NSImage(systemSymbolName: disclosure.expanded ? "chevron.down" : "chevron.right",
                                            accessibilityDescription: nil)
            self.disclosure.symbolConfiguration = .init(pointSize: 8, weight: .bold)
            self.disclosure.setAccessibilityLabel(disclosure.expanded
                ? String.localizedStringWithFormat(NSLocalizedString("history.list.collapseVisits", value: "Collapse %lld visits", comment: "History - Collapse a page's visits"), disclosure.count)
                : String.localizedStringWithFormat(NSLocalizedString("history.list.expandVisits", value: "Expand %lld visits", comment: "History - Expand a page's visits"), disclosure.count))
        } else {
            disclosure.isHidden = true
        }
        toolTip = config.tooltip
        setAccessibilityLabel(config.accessibilityLabel)
        needsLayout = true
    }

    private var isSplit: Bool { config.favicons.count > 1 }

    /// Shows the symbol until the favicon arrives; a reused cell ignores the previous row's icon.
    private func loadFavicon() {
        cancelFavicon?()
        cancelFavicon = nil
        icon.image = config.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        let loader = controller?.parent?.faviconLoader
        splitIcon.load(isSplit ? config.favicons : [], loader: loader)
        guard !isSplit, let favicon = config.favicons.first, let loader else { return }
        cancelFavicon = loader(favicon.profileID, favicon.url) { [weak self] image in
            guard let self, self.config.favicons == [favicon] else { return }
            self.icon.image = image
        }
    }

    override func layout() {
        super.layout()
        let content = bounds.insetBy(dx: HistoryListMetrics.innerInset, dy: 0)
        let midY = bounds.midY
        var x = content.minX + config.indent
        if config.symbol != nil {
            icon.frame = NSRect(x: x, y: midY - 8, width: 16, height: 16)
            splitIcon.frame = icon.frame.insetBy(dx: -1, dy: -1)
            x += 26
        }
        var right = content.maxX
        time.frame = NSRect(x: right - 64, y: midY - 7, width: 64, height: 14)
        right -= 64 + 6
        if !disclosure.isHidden {
            disclosure.sizeToFit()
            let width = disclosure.frame.width
            disclosure.frame = NSRect(x: right - width, y: midY - disclosure.frame.height / 2, width: width,
                                      height: disclosure.frame.height)
            right -= width + 10
        }
        if !warning.isHidden {
            warning.frame = NSRect(x: right - 16, y: midY - 8, width: 16, height: 16)
            right -= 24
        }
        let textWidth = max(0, right - 6 - x)
        if title.isHidden {
            detail.frame = NSRect(x: x, y: midY - 8, width: textWidth, height: 16)
        } else if config.inlineDetail {
            // The title truncates first; the site keeps up to 40% of the line.
            let gap: CGFloat = 8
            let detailWidth = min(ceil(detail.cell?.cellSize.width ?? 0), textWidth * 0.4)
            let titleWidth = min(ceil(title.cell?.cellSize.width ?? 0), max(0, textWidth - detailWidth - gap))
            title.frame = NSRect(x: x, y: midY - 9, width: titleWidth, height: 17)
            detail.frame = NSRect(x: title.frame.maxX + gap, y: midY - 9, width: detailWidth, height: 17)
        } else {
            title.frame = NSRect(x: x, y: midY - 16, width: textWidth, height: 17)
            detail.frame = NSRect(x: x, y: midY + 2, width: textWidth, height: 14)
        }
    }

    @objc private func disclosureClicked() { controller?.toggleDisclosure(rowID: config.rowID) }
}

/// A split's favicons in one tile, laid out like split suggestions in the omnibox.
private final class HistorySplitFaviconView: NSView {
    private var panes: [NSImageView] = []
    private var cancels: [() -> Void] = []

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 3
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func load(_ favicons: [HistoryItemCellView.Favicon], loader: HistoryFaviconLoader?) {
        cancels.forEach { $0() }
        cancels = []
        panes.forEach { $0.removeFromSuperview() }
        panes = favicons.prefix(4).map { favicon in
            let pane = NSImageView()
            pane.imageScaling = .scaleProportionallyUpOrDown
            pane.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            pane.contentTintColor = .secondaryLabelColor
            addSubview(pane)
            if let cancel = loader?(favicon.profileID, favicon.url, { [weak pane] in pane?.image = $0 }) {
                cancels.append(cancel)
            }
            return pane
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        for (pane, frame) in zip(panes, OmniboxSplitFaviconView.paneFrames(count: panes.count, in: bounds)) {
            pane.frame = frame
        }
    }
}
