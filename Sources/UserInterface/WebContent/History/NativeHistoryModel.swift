// Copyright 2026 Phinomenon Inc.
import Foundation
import Observation

enum NativeHistoryTab: String, CaseIterable { case visits = "Visits", archives = "Archived Tabs" }
struct HistoryDeleteConfirmation: Identifiable {
    let id = UUID()
    let ids: Set<String>
    let profileID: String
    let tab: NativeHistoryTab
    let detailByID: [String: String]
    let urlsByID: [String: [String]]
    var details: [String] { ids.sorted().compactMap { detailByID[$0] } }
    var title: String {
        tab == .visits
            ? String.localizedStringWithFormat(NSLocalizedString("history.delete.confirmTitle.visits", value: "Delete %lld items from History?", comment: "History - Delete confirmation title"), ids.count)
            : String.localizedStringWithFormat(NSLocalizedString("history.delete.confirmTitle.archives", value: "Delete %lld archived tabs?", comment: "History - Delete confirmation title for archives"), ids.count)
    }
    var pages: Int {
        let urls = ids.flatMap { urlsByID[$0] ?? [] }
        return tab == .visits ? Set(urls).count : urls.count
    }
}
struct HistoryOpenPage: Hashable {
    let url: String
    let title: String
}
struct HistoryOpenPlan: Identifiable {
    enum Item { case url(HistoryOpenPage), archive(ArchivedHistoryTab) }
    let id = UUID()
    let items: [Item]
    let profileID: String
    let selectedCount: Int
    let pageCount: Int
    var targetSpaces: [String: String] = [:]
    var needsSpace: Bool {
        items.contains { if case .archive(let item) = $0 { return !item.spaceAvailable && targetSpaces[item.id] == nil }; return false }
    }
}

@MainActor @Observable
final class NativeHistoryModel {
    private(set) var profileID: String
    private(set) var profileName: String
    /// In-memory fixtures; opening, restoring and deleting are simulated.
    let isDemo: Bool
    private(set) var tab: NativeHistoryTab = .visits
    private(set) var scenario: HistoryFixtureScenario = .normal
    var filter = HistoryFilter()
    var selecting = false
    var grouped = true
    private(set) var visits: [HistoryVisit] = []
    private(set) var groups: [HistoryGroup] = []
    private(set) var archives: [ArchivedHistoryTab] = []
    private(set) var sourceSpaces: [ArchiveSpace] = []
    private(set) var restoreSpaces: [ArchiveSpace] = []
    private(set) var next: HistoryCursor?
    private(set) var query: HistoryQuery?
    private(set) var loading = true
    private(set) var loadingMore = false
    private(set) var error: String?
    private(set) var pageError: String?
    private(set) var selected: Set<String> = []
    private(set) var expanded: Set<String> = []
    private(set) var groupPages: [String: HistoryPage<HistoryVisit>] = [:]
    private(set) var groupErrors: [String: String] = [:]
    private(set) var groupLoading: Set<String> = []
    private(set) var context: HistoryContext?
    private(set) var contextError: String?
    private(set) var contextLoading = false
    private(set) var contextAnchor: HistoryVisit?
    var pendingDelete: HistoryDeleteConfirmation?
    var pendingOpen: HistoryOpenPlan?
    private(set) var failedDeletion: HistoryDeleteConfirmation?
    private(set) var failedOpen: HistoryOpenPlan?
    var targetSpace = ""
    private(set) var busy = false
    private(set) var opening = false
    private(set) var openCompleted = 0
    private(set) var openTotal = 0
    private(set) var receipts: [String] = []
    var message: String?
    var refreshSuggested = false
    var refreshReason = "The day or time zone changed. Refresh to update date boundaries."
    var enabled = true
    var showRecent = false
    var showCalendar = false
    /// Set when the page opens; the results list takes focus once it is shown.
    var pendingListFocus = false
    var focusedID: String?
    /// The row at the top of the list, restored when the list is rebuilt for the same results; nil is the top.
    var scrollID: String?
    @ObservationIgnored private var queryTab: NativeHistoryTab = .visits

    @ObservationIgnored private var history: any NativeHistoryProviding
    @ObservationIgnored private var archive: any NativeArchiveProviding
    /// Opens pages as new tabs in one batch, activating the first; returns the
    /// indices of the pages that opened. Nil simulates opening.
    @ObservationIgnored private let openTabs: (([HistoryOpenPage]) -> Set<Int>)?
    /// Loads a URL in the tab showing this page. Nil simulates it.
    @ObservationIgnored var navigateCurrentTab: ((String) -> Void)?
    /// Opens URLs in one new browser window of this Profile. Nil simulates opening.
    @ObservationIgnored var openURLsInNewWindow: (([String]) -> Void)?
    /// Nil shows the placeholder icon.
    @ObservationIgnored let faviconLoader: HistoryFaviconLoader?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var contextGeneration = UUID()
    @ObservationIgnored private var filterByTab: [NativeHistoryTab: HistoryFilter] = [:]
    @ObservationIgnored private var scrollByTab: [NativeHistoryTab: String] = [:]
    @ObservationIgnored private var selectionAnchor: String?
    @ObservationIgnored private var pendingSelectionID: String?
    @ObservationIgnored private var stopOpening = false

    init(profileID: String, profileName: String, history: any NativeHistoryProviding, archive: any NativeArchiveProviding,
         isDemo: Bool, openTabs: (([HistoryOpenPage]) -> Set<Int>)?, faviconLoader: HistoryFaviconLoader? = nil,
         now: @escaping () -> Date = Date.init, delay: Duration = .milliseconds(120)) {
        self.profileID = profileID
        self.profileName = profileName
        self.history = history
        self.archive = archive
        self.isDemo = isDemo
        self.openTabs = openTabs
        self.faviconLoader = faviconLoader
        self.now = now
        self.delay = delay
    }

    #if DEBUG || HISTORY_MOCK_HARNESS
    convenience init(now: @escaping () -> Date = Date.init, delay: Duration = .milliseconds(120)) {
        self.init(profileID: "demo-work", profileName: Self.demoProfileName("demo-work"),
                  history: MockHistoryProvider(now: now(), delay: delay), archive: MockArchiveProvider(now: now(), delay: delay),
                  isDemo: true, openTabs: nil, now: now, delay: delay)
    }
    #endif

    private static func demoProfileName(_ id: String) -> String { id == "demo-work" ? "Demo Work" : "Demo Personal" }
    var usesGroups: Bool { tab == .visits && grouped && !selecting }
    var dayHeadings: [String: Date] {
        let items: [(String, Date)] = tab == .archives ? archives.map { ($0.id, $0.date) }
            : usesGroups ? groups.map { ($0.id, $0.latest.date) } : visits.map { ($0.id, $0.date) }
        var result: [String: Date] = [:]
        var previous: Date?
        for (id, date) in items {
            let day = (query?.calendar ?? .current).startOfDay(for: date)
            if day != previous { result[id] = day; previous = day }
        }
        return result
    }
    func timestamp(_ date: Date, includeTime: Bool = true) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: includeTime ? .complete : .omitted,
                                       calendar: query?.calendar ?? .current,
                                       timeZone: query?.calendar.timeZone ?? .current))
    }
    var loadedIDs: [String] { tab == .visits ? visits.map(\.id) : archives.map(\.id) }
    /// A finished query whose results are still on the page, so showing it again needs no reload.
    var hasLoadedResults: Bool { query != nil && !loading }
    var isEmpty: Bool { tab == .archives ? archives.isEmpty : (usesGroups ? groups.isEmpty : visits.isEmpty) }
    var allowsFocusedActivation: Bool { !selecting && canMutate }
    var canMutate: Bool { !busy && !opening && !loading && enabled }
    /// Selected archives restore together only when they share a source Space.
    var canRestoreSelected: Bool {
        Set(archives.filter { selected.contains($0.id) }.map(\.spaceID)).count == 1
    }

    /// With `keepingResults` the current rows stay on screen until the next query replaces them.
    private func invalidate(keepingResults: Bool = false) {
        generation = UUID()
        closeContext()
        if !keepingResults { visits = []; groups = []; archives = []; query = nil }
        next = nil
        selected = []; selectionAnchor = nil; expanded = []; groupPages = [:]; groupErrors = [:]; groupLoading = []
        pendingDelete = nil; pendingOpen = nil; error = nil; pageError = nil
        loading = false; loadingMore = false
    }

    func beginQueryChange() {
        guard !busy, !opening else { return }
        let hadSelection = !selected.isEmpty
        let narrowed = loadedVisits(narrowedTo: filter)
        invalidate(keepingResults: true)
        if let narrowed { visits = narrowed }
        loading = true
        // New filters start at the top; switching tabs keeps each tab's position.
        if tab == queryTab { scrollID = nil }
        queryTab = tab
        if hadSelection {
            message = NSLocalizedString("history.message.filtersChanged", value: "Filters changed. Selection cleared.", comment: "History - Filter change cleared the selection")
        }
    }

    /// The loaded visits inside a narrower date range. They are the newest N of the current query, so the ones in a
    /// range inside it start its results; the rest follow when the query returns. Nil when there are none to show
    /// and the range may hold more. Keyword and host changes use Chromium's matching.
    private func loadedVisits(narrowedTo filter: HistoryFilter) -> [HistoryVisit]? {
        guard tab == .visits, !usesGroups, error == nil, let current = query,
              filter.keyword == current.filter.keyword, filter.host == current.filter.host,
              let narrower = try? HistoryQuery(profileID: profileID, filter: filter, now: now(), calendar: current.calendar)
        else { return nil }
        let startsInside = current.begin.map { begin in narrower.begin.map { $0 >= begin } ?? false } ?? true
        // A range that reached the present when it was queried covers everything up to now.
        let endsInside = narrower.end <= current.end || current.end > current.calendar.startOfDay(for: now())
        let complete = next == nil || narrower.begin.map { begin in visits.last.map { $0.date < begin } ?? false } ?? false
        guard startsInside, endsInside else { return nil }
        let matching = visits.filter { visit in narrower.begin.map { visit.date >= $0 } ?? true && visit.date < narrower.end }
        return complete || !matching.isEmpty ? matching : nil
    }

    func setProfile(_ value: String, name: String? = nil) {
        guard !busy, !opening, value != profileID else { return }
        failedDeletion = nil; failedOpen = nil
        profileID = value; filter = HistoryFilter(); filterByTab = [:]; scrollByTab = [:]; scrollID = nil
        sourceSpaces = []; restoreSpaces = []
        profileName = name ?? Self.demoProfileName(value)
        invalidate()
        message = NSLocalizedString("history.message.profileChanged", value: "Profile changed. Selection and filters cleared.", comment: "History - Profile switched")
    }
    func setTab(_ value: NativeHistoryTab) {
        guard !busy, !opening, value != tab else { return }
        filterByTab[tab] = filter
        scrollByTab[tab] = scrollID
        tab = value; filter = filterByTab[value] ?? HistoryFilter(); selecting = false
        invalidate(); scrollID = scrollByTab[value]
    }
    func resetFixtures() async { setScenario(scenario); await reload() }

    func setScenario(_ value: HistoryFixtureScenario) {
        #if DEBUG || HISTORY_MOCK_HARNESS
        guard isDemo, !busy, !opening else { return }
        scenario = value
        failedDeletion = nil; failedOpen = nil
        history = MockHistoryProvider(now: now(), scenario: value, delay: delay)
        archive = MockArchiveProvider(now: now(), scenario: value, delay: delay)
        invalidate(); message = "Fixtures reset. Real browser data is never read or changed."
        #endif
    }
    func simulateArrival() async {
        #if DEBUG || HISTORY_MOCK_HARNESS
        guard let provider = history as? MockHistoryProvider, !busy, !opening else { return }
        await provider.addDemoVisit(profileID: profileID, now: now())
        refreshReason = "A new demo visit is available. Refresh to view it; current results stay in place."
        refreshSuggested = true
        #endif
    }
    /// Chromium reported new or deleted visits for this Profile.
    func historyChanged(deleted: Bool) {
        guard tab == .visits, !isDemo, !busy else { return }
        refreshReason = deleted
            ? NSLocalizedString("history.message.visitsChanged", value: "History changed. Refresh to see the current records.", comment: "History - Visits were deleted elsewhere")
            : NSLocalizedString("history.message.newVisits", value: "New history is available. Refresh to see it; current results stay in place.",
                     comment: "History - New visits arrived")
        refreshSuggested = true
    }
    /// The archive store changed outside this page's own restore or delete.
    func archivesChanged() {
        guard tab == .archives, !isDemo, !busy, !opening else { return }
        refreshReason = NSLocalizedString("history.message.archivesChanged", value: "Archived tabs changed. Refresh to see the current list.",
                               comment: "History - Archived tabs were added or removed elsewhere")
        refreshSuggested = true
    }
    func spaceName(_ id: String) -> String {
        (restoreSpaces + sourceSpaces).first { $0.id == id }?.name ?? id
    }
    func disable() { guard !busy, !opening else { return }; enabled = false; invalidate() }
    /// Leaving the page drops in-flight requests but keeps loaded results for when it shows again.
    func suspend() {
        generation = UUID(); closeContext(); pendingDelete = nil; pendingOpen = nil; selected = []
        loadingMore = false; groupLoading = []
    }
    func closeContext() {
        contextGeneration = UUID(); context = nil; contextAnchor = nil; contextError = nil; contextLoading = false
    }

    func reload() async {
        guard enabled, !busy, !opening else { return }
        let hadSelection = !selected.isEmpty
        invalidate(keepingResults: true)
        if hadSelection {
            message = NSLocalizedString("history.message.refreshed", value: "Results refreshed. Selection cleared.", comment: "History - Reload cleared the selection")
        }
        let token = generation
        loading = true
        refreshSuggested = false
        do {
            let query = try HistoryQuery(profileID: profileID, filter: filter, now: now())
            self.query = query
            if tab == .archives {
                let page = try await archive.archives(query, cursor: nil, limit: 150)
                let sources = await archive.sourceSpaces(profileID: query.profileID)
                let destinations = await archive.restoreSpaces(profileID: query.profileID)
                guard token == generation, !Task.isCancelled else { return }
                archives = page.items; next = page.next
                sourceSpaces = sources; restoreSpaces = destinations
                applyPendingSelection()
            } else if usesGroups {
                let page = try await history.groups(query, cursor: nil, limit: 150)
                guard token == generation, !Task.isCancelled else { return }
                groups = page.items; next = page.next
            } else {
                let page = try await history.visits(query, cursor: nil, limit: 150)
                guard token == generation, !Task.isCancelled else { return }
                visits = page.items; next = page.next
                applyPendingSelection()
            }
        } catch is CancellationError {
        } catch {
            if token == generation {
                self.error = error.localizedDescription
                visits = []; groups = []; archives = []
            }
        }
        if token == generation { loading = false }
    }

    func loadMore() async {
        guard let query, let next, !loadingMore, !loading else { return }
        let token = generation
        loadingMore = true; pageError = nil
        do {
            if tab == .archives {
                let page = try await archive.archives(query, cursor: next, limit: 150)
                guard token == generation else { return }
                archives += page.items; self.next = page.next
            } else if usesGroups {
                let page = try await history.groups(query, cursor: next, limit: 150)
                guard token == generation else { return }
                groups += page.items; self.next = page.next
            } else {
                let page = try await history.visits(query, cursor: next, limit: 150)
                guard token == generation else { return }
                visits += page.items; self.next = page.next
            }
        } catch is CancellationError {
        } catch { if token == generation { pageError = error.localizedDescription } }
        if token == generation { loadingMore = false }
    }

    func expand(_ group: HistoryGroup) async {
        if expanded.contains(group.id) { expanded.remove(group.id); return }
        expanded.insert(group.id)
        if groupPages[group.id] == nil { await loadGroup(group) }
    }
    func loadGroup(_ group: HistoryGroup) async {
        guard let query, !groupLoading.contains(group.id) else { return }
        let token = generation
        groupLoading.insert(group.id); groupErrors[group.id] = nil
        do {
            let previous = groupPages[group.id]
            let page = try await history.groupVisits(group, query: query, cursor: previous?.next)
            guard token == generation else { return }
            groupPages[group.id] = HistoryPage(items: (previous?.items ?? []) + page.items, next: page.next)
        } catch is CancellationError {
        } catch { if token == generation { groupErrors[group.id] = error.localizedDescription } }
        if token == generation { groupLoading.remove(group.id) }
    }

    func showContext(_ visit: HistoryVisit) async {
        guard let query else { return }
        closeContext(); contextAnchor = visit; contextLoading = true
        let token = contextGeneration
        do {
            let value = try await history.context(visit, query: query)
            guard token == contextGeneration else { return }
            context = value
        } catch { if token == contextGeneration { contextError = error.localizedDescription } }
        if token == contextGeneration { contextLoading = false }
    }
    func moreContext(before: Bool) async {
        guard let query, let context, !contextLoading,
              let cursor = before ? context.before.next : context.after.next else { return }
        let token = contextGeneration
        contextLoading = true; contextError = nil
        do {
            let page = try await history.contextPage(context.anchor, query: query, before: before, cursor: cursor)
            guard token == contextGeneration else { return }
            self.context = HistoryContext(anchor: context.anchor,
                before: before ? HistoryPage(items: context.before.items + page.items, next: page.next) : context.before,
                after: before ? context.after : HistoryPage(items: context.after.items + page.items, next: page.next))
        } catch { if token == contextGeneration { contextError = error.localizedDescription } }
        if token == contextGeneration { contextLoading = false }
    }

    func toggle(_ id: String, extending: Bool = false) {
        guard canMutate, loadedIDs.contains(id) else { return }
        if extending, let anchor = selectionAnchor, let start = loadedIDs.firstIndex(of: anchor), let end = loadedIDs.firstIndex(of: id) {
            let ids = loadedIDs[min(start, end)...max(start, end)]
            selected.formUnion(ids.filter { !selected.contains($0) }.prefix(max(0, 500 - selected.count)))
        } else if selected.contains(id) { selected.remove(id) }
        else if selected.count < 500 { selected.insert(id) }
        else { message = HistoryFailure.tooMany.localizedDescription }
        selectionAnchor = id
    }
    /// Enters selection mode, which lists individual visits, keeping `id` selected once it loads.
    func startSelecting(_ id: String?) {
        guard canMutate, !selecting else { return }
        let reloads = usesGroups
        selecting = true
        if reloads { pendingSelectionID = id } else if let id { toggle(id) }
    }
    /// Mirrors the list's native selection; more than one item is multi-selection.
    func setSelection(_ ids: [String], focusedID: String?) {
        self.focusedID = focusedID
        guard ids.count > 1 else {
            selecting = false
            clearSelection()
            return
        }
        if ids.count > 500 { message = HistoryFailure.tooMany.localizedDescription }
        selected = Set(ids.prefix(500))
        selectionAnchor = ids.last
        selecting = true
    }
    /// Row checkbox: the first check enters selection mode and clearing the last one leaves it.
    func check(_ id: String, extending: Bool = false) {
        guard selecting else { startSelecting(id); return }
        toggle(id, extending: extending)
        if selected.isEmpty { selecting = false; selectionAnchor = nil }
    }
    private func applyPendingSelection() {
        guard let id = pendingSelectionID else { return }
        pendingSelectionID = nil
        guard selecting, loadedIDs.contains(id) else { return }
        selected = [id]; selectionAnchor = id; focusedID = id; scrollID = id
    }
    func selectLoaded() { guard canMutate else { return }; selected = Set(loadedIDs.prefix(500)); if loadedIDs.count > 500 { message = NSLocalizedString("history.message.selectionLimited", value: "Selected the first 500 loaded records. Process these before selecting more.", comment: "History - Select All stopped at the 500-record limit") } }
    func clearSelection() { selected = []; selectionAnchor = nil }

    func prepareDelete(ids: Set<String>? = nil) {
        guard canMutate else { return }
        let loadedVisits = visits + groups.map(\.latest) + groupPages.values.flatMap(\.items)
        let eligibleIDs = tab == .visits ? loadedVisits.map(\.id) : loadedIDs
        let ids = (ids ?? selected).intersection(Set(eligibleIDs))
        guard !ids.isEmpty else { return }
        var details: [String: String] = [:]
        var urls: [String: [String]] = [:]
        if tab == .visits {
            let items = loadedVisits.filter { ids.contains($0.id) }
            for item in items {
                details[item.id] = "\(item.date.formatted(date: .abbreviated, time: .complete)) · \(item.url)"
                urls[item.id] = [item.url]
            }
        } else {
            let items = archives.filter { ids.contains($0.id) }
            for item in items {
                details[item.id] = "\(item.date.formatted(date: .abbreviated, time: .complete)) · \(item.members.map(\.url).joined(separator: " | "))"
                urls[item.id] = item.members.map(\.url)
            }
        }
        pendingDelete = HistoryDeleteConfirmation(ids: ids, profileID: profileID, tab: tab, detailByID: details, urlsByID: urls)
    }

    func retryFailedDeletion() {
        guard canMutate, let failedDeletion, failedDeletion.profileID == profileID, failedDeletion.tab == tab else { return }
        pendingDelete = failedDeletion
    }

    func confirmDelete(_ confirmed: HistoryDeleteConfirmation? = nil) async {
        guard let request = confirmed ?? pendingDelete, canMutate, request.profileID == profileID, request.tab == tab else { return }
        pendingDelete = nil; failedDeletion = nil; busy = true
        do {
            var result = try await request.tab == .visits
                ? history.delete(request.ids, profileID: request.profileID)
                : archive.delete(request.ids, profileID: request.profileID)
            if !result.unknown.isEmpty {
                let remaining = await request.tab == .visits
                    ? history.existing(result.unknown, profileID: request.profileID)
                    : archive.existing(result.unknown, profileID: request.profileID)
                result.missing.formUnion(result.unknown.subtracting(remaining))
                result.failed.formUnion(remaining)
                result.unknown = []
            }
            message = isDemo
                ? "Demo deletion: \(result.removed.count) deleted, \(result.missing.count) absent after verification, \(result.failed.count) failed. No real data changed."
                : Self.deletionSummary(result)
            let failures = result.failed
            if !failures.isEmpty {
                failedDeletion = HistoryDeleteConfirmation(ids: failures, profileID: request.profileID, tab: request.tab,
                    detailByID: request.detailByID, urlsByID: request.urlsByID)
            }
            busy = false
            await reload()
            selected = failures.intersection(Set(loadedIDs))
        } catch {
            failedDeletion = request
            busy = false
            message = isDemo ? "Demo deletion failed: \(error.localizedDescription)"
                : String.localizedStringWithFormat(NSLocalizedString("history.message.deleteFailed", value: "Couldn't delete: %@", comment: "History - Deletion request failed"), error.localizedDescription)
        }
    }

    func clearHistory(_ period: HistoryClearPeriod, includeSiteData: Bool) async {
        guard canMutate else { return }
        busy = true
        do {
            try await history.clear(period, includeSiteData: includeSiteData, profileID: profileID)
            busy = false
            message = isDemo ? "Demo history cleared. No real data changed."
                : NSLocalizedString("history.message.cleared", value: "History cleared", comment: "History - Clear History finished")
            await reload()
        } catch {
            busy = false
            message = isDemo ? "Demo clear failed: \(error.localizedDescription)"
                : String.localizedStringWithFormat(NSLocalizedString("history.message.clearFailed", value: "Couldn't clear history: %@", comment: "History - Clear History failed"), error.localizedDescription)
        }
    }

    private static func deletionSummary(_ result: HistoryDeletion) -> String {
        var parts = [String.localizedStringWithFormat(NSLocalizedString("history.message.deletedCount", value: "Deleted %lld", comment: "History - Number of deleted records"), result.removed.count)]
        if !result.missing.isEmpty {
            parts.append(String.localizedStringWithFormat(NSLocalizedString("history.message.missingCount", value: "%lld no longer existed", comment: "History - Records already gone when deleting"), result.missing.count))
        }
        if !result.failed.isEmpty {
            parts.append(String.localizedStringWithFormat(NSLocalizedString("history.message.failedCount", value: "%lld failed", comment: "History - Records that couldn't be deleted"), result.failed.count))
        }
        return parts.joined(separator: " · ")
    }

    func prepareOpen(visits: [HistoryVisit]? = nil, archives: [ArchivedHistoryTab]? = nil) {
        guard canMutate else { return }
        var items: [HistoryOpenPlan.Item] = []
        var count = 0
        var pages = 0
        if archives == nil, tab == .archives, !canRestoreSelected { return }
        if let archives = archives ?? (tab == .archives ? self.archives.filter { selected.contains($0.id) } : nil) {
            count = archives.count
            pages = archives.reduce(0) { $0 + $1.members.count }
            items = archives.map { .archive($0) }
        } else {
            let visits = visits ?? self.visits.filter { selected.contains($0.id) }
            count = visits.count
            var seen = Set<String>()
            for visit in visits where seen.insert(visit.url).inserted {
                items.append(.url(HistoryOpenPage(url: visit.url, title: visit.title)))
            }
            pages = items.count
        }
        guard pages > 0 else { return }
        guard pages <= 50 else { message = HistoryFailure.tooMany.localizedDescription; return }
        targetSpace = ""
        pendingOpen = HistoryOpenPlan(items: items, profileID: profileID, selectedCount: count, pageCount: pages)
    }
    func retryFailedOpen() {
        guard canMutate, let failedOpen, failedOpen.profileID == profileID else { return }
        targetSpace = ""
        pendingOpen = failedOpen
    }
    func stopOpenQueue() { stopOpening = true }

    func openInCurrentTab(_ visit: HistoryVisit) {
        guard canMutate, visit.profileID == profileID, historyURLIsSafe(visit.url) else { return }
        guard let navigateCurrentTab else {
            message = "Simulated opening \(visit.url) in this tab. No page was opened."
            return
        }
        navigateCurrentTab(visit.url)
    }

    func openInNewWindow(_ visit: HistoryVisit) {
        guard canMutate, visit.profileID == profileID, historyURLIsSafe(visit.url) else { return }
        openInNewWindow([visit.url])
    }

    func openSelectedInNewWindow() {
        guard canMutate else { return }
        var seen = Set<String>()
        let urls = visits.filter { selected.contains($0.id) }.map(\.url)
            .filter { historyURLIsSafe($0) && seen.insert($0).inserted }
        guard !urls.isEmpty else { return }
        guard urls.count <= 50 else { message = HistoryFailure.tooMany.localizedDescription; return }
        openInNewWindow(urls)
    }

    private func openInNewWindow(_ urls: [String]) {
        guard let openURLsInNewWindow else {
            message = "Simulated opening \(urls.count) pages in a new window. No window was opened."
            return
        }
        openURLsInNewWindow(urls)
    }

    func runOpenQueue() async {
        guard let plan = pendingOpen, canMutate, plan.profileID == profileID,
              !plan.needsSpace || !targetSpace.isEmpty else { return }
        pendingOpen = nil; failedOpen = nil; openCompleted = 0; openTotal = plan.items.count
        let pages = plan.items.compactMap { item -> HistoryOpenPage? in
            if case .url(let page) = item { return page }
            return nil
        }
        var retryItems: [HistoryOpenPlan.Item]
        var destinations = plan.targetSpaces
        if pages.isEmpty {
            opening = true; stopOpening = false
            (retryItems, destinations) = await restoreArchives(plan)
            opening = false
        } else {
            retryItems = openPagesInBatch(pages, profileID: plan.profileID).map { .url($0) }
        }
        if receipts.count > 100 { receipts = Array(receipts.suffix(100)) }
        if !retryItems.isEmpty {
            let pages = retryItems.reduce(0) { count, item in
                if case .archive(let archive) = item { return count + archive.members.count }
                return count + 1
            }
            failedOpen = HistoryOpenPlan(items: retryItems, profileID: plan.profileID, selectedCount: retryItems.count, pageCount: pages, targetSpaces: destinations)
        }
        // Restored archives leave the store; reload so the list matches it.
        if pages.isEmpty { clearSelection(); await reload() }
        if isDemo {
            message = "Demo queue processed \(openCompleted)/\(openTotal) items. See operation receipts; real tabs and archives were not changed."
        }
    }

    /// Returns the pages that did not open.
    private func openPagesInBatch(_ pages: [HistoryOpenPage], profileID: String) -> [HistoryOpenPage] {
        let safe = pages.filter { historyURLIsSafe($0.url) }
        var failed = pages.filter { !historyURLIsSafe($0.url) }
        if let openTabs {
            let opened = openTabs(safe)
            for (index, page) in safe.enumerated() {
                if opened.contains(index) {
                    receipts.append("Opened \(page.url)")
                } else {
                    failed.append(page)
                }
            }
        } else {
            receipts += safe.map { "Simulated new tab in \(profileID): \($0.url). No browser tab was opened." }
        }
        receipts += failed.map { "Failed: \($0.url)" }
        openCompleted = pages.count
        return failed
    }

    /// Archives bound for the same Space restore in one batch.
    private func restoreArchives(_ plan: HistoryOpenPlan) async -> ([HistoryOpenPlan.Item], [String: String]) {
        let chosenSpace = targetSpace
        var destinations = plan.targetSpaces
        var batches: [(space: String, items: [ArchivedHistoryTab])] = []
        for case .archive(let archived) in plan.items {
            let destination = destinations[archived.id] ?? (archived.spaceAvailable ? archived.spaceID : chosenSpace)
            destinations[archived.id] = destination
            if let index = batches.firstIndex(where: { $0.space == destination }) {
                batches[index].items.append(archived)
            } else {
                batches.append((destination, [archived]))
            }
        }
        var retryItems: [HistoryOpenPlan.Item] = []
        for (index, batch) in batches.enumerated() {
            if stopOpening || Task.isCancelled {
                retryItems += batches[index...].flatMap { $0.items.map { .archive($0) } }
                break
            }
            do {
                let result = try await archive.restore(batch.items, targetSpace: batch.space)
                receipts += result.messages
                retryItems += batch.items.filter { !result.restored.contains($0.id) }.map { .archive($0) }
            } catch is CancellationError { break }
            catch {
                retryItems += batch.items.map { .archive($0) }
                receipts.append("Failed: \(error.localizedDescription)")
            }
            openCompleted += batch.items.count
        }
        return (retryItems, destinations)
    }
}
