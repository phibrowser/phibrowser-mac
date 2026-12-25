// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine

/// Phi's side of the Site Preview protocol (Mirage `docs/site-preview.md`).
///
/// Mirage only answers queries, so this store decides when to ask and keeps
/// the results: a hover shows the cached preview at once and refreshes it
/// when it is older than `maxAge`. Pinned tabs and bookmarks in the sidebar
/// are also watched and re-queried every `pollInterval(for:)`, so the card
/// is current when it opens and the pinned tab's dot stays right.
@MainActor
final class SitePreviewStore: ObservableObject {
    static let shared = SitePreviewStore(windowHasBrowser: { windowID in
        BrowserWindowControllersManager.shared.controller(for: windowID).map { !$0.isDormant } ?? false
    })

    struct Key: Hashable {
        let profileID: String
        let url: String
    }

    struct Entry: Equatable {
        var preview: SitePreview?
        var fetchedAt: Date?
        var isLoading = false
        var failed = false
        /// When the last query started, whether or not it succeeded.
        var requestedAt: Date?
        /// The site queried, so turning it off drops the entry even while
        /// Mirage's services are unknown.
        var service: SitePreviewService?
        /// The query the entry waits for; replies to any other are ignored.
        var requestID: String?
    }

    static let describeType = "sitePreview.describe"
    static let describeResultType = "sitePreview.describeResult"
    static let queryType = "sitePreview.query"
    static let queryResultType = "sitePreview.queryResult"

    private static let maxAge: TimeInterval = 30
    private static let replyTimeout: TimeInterval = 8
    private static let itemLimit = 10
    /// How often watched items are checked for a due query. The tolerance
    /// lets the system coalesce the wake-up with others.
    private static let pollTick: TimeInterval = 60
    private static let pollTolerance: TimeInterval = 20
    /// Intervals stretch by this much in Low Power Mode.
    private static let lowPowerFactor: Double = 3

    @Published private(set) var capabilities: SitePreviewCapabilities?
    @Published private(set) var entries: [Key: Entry] = [:]
    /// Settings; see `SitePreviewSiteSettings`.
    @Published private(set) var fetchingServices: Set<SitePreviewService>
    @Published private(set) var showsDot: Bool

    private enum QueryFailure: String, Error {
        /// Chromium found no Browser for the window, so Mirage never got the query.
        case undelivered
        case timeout
        case undecodable
    }

    /// Returns whether Chromium accepted the message for a Browser.
    private let broadcast: @MainActor (String, String) -> Bool
    private let now: () -> Date
    private var pendingQueries: [String: CheckedContinuation<Result<SitePreviewQueryResult, QueryFailure>, Never>] = [:]
    private var describeRequestID: String?
    private let isAppVisible: @MainActor () -> Bool
    /// Whether Chromium has a Browser under the window id. A dormant Space
    /// session has reserved its id and built its sidebar without one, and a
    /// message routed through it is dropped.
    private let windowHasBrowser: @MainActor (Int) -> Bool
    /// Watch counts per key and window; queries go through a window still watching.
    private var watchers: [Key: [Int: Int]] = [:]
    private var pollTimer: Timer?
    private var occlusionObserver: AnyCancellable?
    private let defaults: UserDefaults
    private var defaultsObserver: AnyCancellable?

    init(
        broadcast: @escaping @MainActor (String, String) -> Bool = { type, payload in
            ChromiumLauncher.sharedInstance().bridge?
                .broadcastMessageToExtensions(withType: type, payload: payload) ?? false
        },
        now: @escaping () -> Date = Date.init,
        isAppVisible: @escaping @MainActor () -> Bool = {
            NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
        },
        windowHasBrowser: @escaping @MainActor (Int) -> Bool = { _ in true },
        defaults: UserDefaults = .standard
    ) {
        self.broadcast = broadcast
        self.now = now
        self.isAppVisible = isAppVisible
        self.windowHasBrowser = windowHasBrowser
        self.defaults = defaults
        fetchingServices = SitePreviewSiteSettings.fetchingServices(in: defaults)
        showsDot = SitePreviewSiteSettings.showsDot(in: defaults)
        defaultsObserver = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.siteSettingsChanged() }
            }
    }

    /// The service that previews `url`. Nil for a site turned off in
    /// settings, and until Mirage has described its services; the first
    /// call asks it to.
    func capability(for url: String, windowID: Int) -> SitePreviewCapability? {
        guard !fetchingServices.isEmpty else { return nil }
        guard let capabilities else {
            requestDescribe(windowID: windowID)
            return nil
        }
        guard let capability = capabilities.capability(for: url),
              let service = capability.service,
              fetchingServices.contains(service) else { return nil }
        return capability
    }

    private func isFetching(_ url: String) -> Bool {
        guard let service = capabilities?.capability(for: url)?.service else { return false }
        return fetchingServices.contains(service)
    }

    /// Drops what turned-off sites had fetched, so their dots and subtitles
    /// clear, and queries sites turned back on right away.
    func siteSettingsChanged() {
        let dot = SitePreviewSiteSettings.showsDot(in: defaults)
        if dot != showsDot {
            showsDot = dot
        }
        let fetching = SitePreviewSiteSettings.fetchingServices(in: defaults)
        guard fetching != fetchingServices else { return }
        fetchingServices = fetching
        entries = entries.filter { $0.value.service.map(fetching.contains) ?? true }
        updatePolling()
        pollWatched()
    }

    func entry(for key: Key) -> Entry? {
        entries[key]
    }

    /// Queries Mirage unless a fresh result or a query is already there.
    func refreshIfNeeded(key: Key, windowID: Int) {
        refresh(key: key, windowID: windowID, ignoresMaxAge: false)
    }

    /// Re-queries the watched items of the service `url` belongs to, now:
    /// leaving its tab may have read mail or updated issues, so the dots and
    /// subtitles should not wait for the next poll.
    func refreshWatched(leaving url: String, profileID: String) {
        guard let capabilities,
              let service = capabilities.capability(for: url)?.service else { return }
        for (key, windows) in watchers where key.profileID == profileID {
            guard capabilities.capability(for: key.url)?.service == service,
                  let windowID = windows.keys.first else { continue }
            refresh(key: key, windowID: windowID, ignoresMaxAge: true)
        }
    }

    /// Re-queries the items a window's Space watches when it comes on screen,
    /// except those fetched within `maxAge`: a quick run of Space switches
    /// shares most items and should not repeat their queries.
    func refreshWatched(inWindow windowID: Int) {
        for (key, windows) in watchers where windows[windowID] != nil {
            refreshIfNeeded(key: key, windowID: windowID)
        }
    }

    private func refresh(key: Key, windowID: Int, ignoresMaxAge: Bool) {
        guard let windowID = browserWindow(for: key, preferring: windowID),
              let capability = capability(for: key.url, windowID: windowID),
              let service = capability.service else { return }
        var entry = entries[key] ?? Entry()
        if entry.isLoading { return }
        if !ignoresMaxAge, let fetchedAt = entry.fetchedAt, now().timeIntervalSince(fetchedAt) < Self.maxAge {
            return
        }
        let requestID = UUID().uuidString
        entry.isLoading = true
        entry.requestedAt = now()
        entry.service = service
        entry.requestID = requestID
        entries[key] = entry
        Task {
            // The site may have been turned off before this task ran, possibly
            // before the defaults notification reached the store.
            guard SitePreviewSiteSettings.fetchingServices(in: defaults).contains(service),
                  entries[key]?.requestID == requestID else { return }
            let outcome = await query(
                requestID: requestID, service: service, url: key.url,
                sections: capability.sections, windowID: windowID)
            apply(outcome, for: key, requestID: requestID, windowID: windowID)
        }
    }

    /// `windowID` when Chromium has a Browser for it, else another window
    /// watching `key` that has one. Nil defers the query to a later poll.
    private func browserWindow(for key: Key, preferring windowID: Int) -> Int? {
        if windowHasBrowser(windowID) { return windowID }
        return watchers[key]?.keys.first { windowHasBrowser($0) }
    }

    /// Ignores a reply the entry no longer waits for: its site was turned
    /// off, or a newer query replaced it.
    private func apply(
        _ outcome: Result<SitePreviewQueryResult, QueryFailure>,
        for key: Key,
        requestID: String,
        windowID: Int
    ) {
        let result = try? outcome.get()
        if let result, result.capabilitiesVersion != capabilities?.capabilitiesVersion {
            capabilities = nil
            updatePolling()
        }
        guard var entry = entries[key], entry.requestID == requestID else { return }
        entry.isLoading = false
        entry.requestID = nil
        if let preview = result?.preview {
            entry.preview = preview
            entry.fetchedAt = now()
            entry.failed = false
        } else {
            entry.failed = true
            let error = switch outcome {
            case .success(let result): result.error ?? "noPreview"
            case .failure(let failure): failure.rawValue
            }
            AppLogWarn("[SitePreview] query failed url=\(key.url) windowId=\(windowID) error=\(error)")
        }
        entries[key] = entry
    }

    private func requestDescribe(windowID: Int) {
        guard describeRequestID == nil, windowHasBrowser(windowID) else { return }
        let requestID = UUID().uuidString
        describeRequestID = requestID
        guard broadcast(Self.describeType, Self.json(["requestId": requestID, "windowId": windowID])) else {
            if describeRequestID == requestID {
                describeRequestID = nil
            }
            AppLogWarn("[SitePreview] describe undelivered windowId=\(windowID)")
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.replyTimeout * 1_000_000_000))
            guard let self, self.describeRequestID == requestID else { return }
            self.describeRequestID = nil
            AppLogWarn("[SitePreview] describe timed out")
        }
    }

    private func query(
        requestID: String,
        service: SitePreviewService,
        url: String,
        sections: [String],
        windowID: Int
    ) async -> Result<SitePreviewQueryResult, QueryFailure> {
        let payload = Self.json([
            "requestId": requestID,
            "windowId": windowID,
            "service": service.rawValue,
            "url": url,
            "sections": sections,
            "limit": Self.itemLimit,
        ])
        return await withCheckedContinuation { continuation in
            pendingQueries[requestID] = continuation
            guard broadcast(Self.queryType, payload) else {
                pendingQueries.removeValue(forKey: requestID)?.resume(returning: .failure(.undelivered))
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.replyTimeout * 1_000_000_000))
                self?.pendingQueries.removeValue(forKey: requestID)?.resume(returning: .failure(.timeout))
            }
        }
    }

    // MARK: Watching

    /// How often a watched item is re-queried. New Gmail mail cannot be
    /// foreseen, so it is the most frequent; Calendar events are known ahead,
    /// so its dot can lag by an interval, as can the bookmark subtitles.
    static func pollInterval(for service: SitePreviewService) -> TimeInterval {
        switch service {
        case .gmail: 3 * 60
        case .googleCalendar, .linear: 10 * 60
        case .notion: 15 * 60
        }
    }

    /// Keeps `key` fresh while the returned token lives: queried now, then
    /// every `pollInterval(for:)` while a Phi window is on screen. Keys that
    /// match no service are kept but never queried.
    func watch(key: Key, windowID: Int) -> AnyCancellable {
        watchers[key, default: [:]][windowID, default: 0] += 1
        if isAppVisible() {
            poll(key: key, windowID: windowID)
        }
        updatePolling()
        return AnyCancellable { [weak self] in
            Task { @MainActor in self?.unwatch(key: key, windowID: windowID) }
        }
    }

    private func unwatch(key: Key, windowID: Int) {
        guard var windows = watchers[key], let count = windows[windowID] else { return }
        windows[windowID] = count > 1 ? count - 1 : nil
        watchers[key] = windows.isEmpty ? nil : windows
        updatePolling()
    }

    /// One timer for every watched key, so due queries go out together and
    /// wake Mirage once. It runs only while some site is turned on and a
    /// watched URL has one of them (or capabilities are still unknown).
    /// Nothing is queried while every Phi
    /// window is hidden or covered; the first window back on screen catches up.
    private func updatePolling() {
        let needed = !fetchingServices.isEmpty && watchers.keys.contains { key in
            capabilities == nil || isFetching(key.url)
        }
        guard needed else {
            pollTimer?.invalidate()
            pollTimer = nil
            occlusionObserver = nil
            return
        }
        guard pollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollTick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollWatched() }
        }
        timer.tolerance = Self.pollTolerance
        pollTimer = timer
        occlusionObserver = NotificationCenter.default
            .publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .sink { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let window = notification.object as? NSWindow,
                          window.occlusionState.contains(.visible) else { return }
                    self?.pollWatched()
                }
            }
    }

    func pollWatched() {
        guard isAppVisible() else { return }
        for (key, windows) in watchers {
            if let windowID = windows.keys.first {
                poll(key: key, windowID: windowID)
            }
        }
    }

    private func poll(key: Key, windowID: Int) {
        guard let windowID = browserWindow(for: key, preferring: windowID),
              let service = capability(for: key.url, windowID: windowID)?.service else { return }
        var interval = Self.pollInterval(for: service)
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            interval *= Self.lowPowerFactor
        }
        if let requestedAt = entries[key]?.requestedAt,
           now().timeIntervalSince(requestedAt) < interval {
            return
        }
        refreshIfNeeded(key: key, windowID: windowID)
    }

    // MARK: Replies from Mirage

    func handleDescribeResult(payload: String) {
        guard let data = payload.data(using: .utf8),
              let result = try? JSONDecoder().decode(SitePreviewDescribeResult.self, from: data),
              result.requestId == describeRequestID else { return }
        describeRequestID = nil
        capabilities = SitePreviewCapabilities(
            capabilitiesVersion: result.capabilitiesVersion, services: result.services)
        updatePolling()
        pollWatched()
    }

    func handleQueryResult(payload: String) {
        guard let data = payload.data(using: .utf8) else { return }
        do {
            let result = try JSONDecoder().decode(SitePreviewQueryResult.self, from: data)
            pendingQueries.removeValue(forKey: result.requestId)?.resume(returning: .success(result))
        } catch {
            AppLogWarn("[SitePreview] undecodable query result: \(error)")
            if let requestID = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["requestId"] as? String {
                pendingQueries.removeValue(forKey: requestID)?.resume(returning: .failure(.undecodable))
            }
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }
}

/// A sidebar item's registration with `SitePreviewStore.watch`: keeps the
/// item's URL polled and reports its entry as it changes.
@MainActor
final class SitePreviewSidebarWatch {
    private var key: SitePreviewStore.Key?
    private var watch: AnyCancellable?
    private var entriesSubscription: AnyCancellable?

    /// `onChange` gets the entry now and whenever the store publishes its
    /// entries or the dot setting, so a time-based reading of it stays current.
    /// Unbinds when `url` is nil.
    func bind(url: String?, browserState: BrowserState?, onChange: @escaping (SitePreviewStore.Entry?) -> Void) {
        let key = url.flatMap { url in
            browserState.map { SitePreviewStore.Key(profileID: $0.profileId, url: url) }
        }
        guard key != self.key else { return }
        self.key = key
        watch = nil
        entriesSubscription = nil
        guard let key, let browserState else {
            onChange(nil)
            return
        }
        let store = SitePreviewStore.shared
        watch = store.watch(key: key, windowID: browserState.windowId)
        entriesSubscription = store.$entries
            .combineLatest(store.$showsDot) { entries, _ in entries }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] entries in
                MainActor.assumeIsolated {
                    guard self?.key == key else { return }
                    onChange(entries[key])
                }
            }
    }
}
