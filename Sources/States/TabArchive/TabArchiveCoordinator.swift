// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import Combine

/// App-lifetime scheduling only. BrowserState owns live tabs, LocalStore owns
/// durable data, and SpaceManager owns destination routing. No parallel tab tree.
/// The scheduler archives idle tabs. Ordinary tab closes never enter this path.
@MainActor
final class TabArchiveCoordinator {
    private let storeProvider: () -> LocalStore?
    private let closeTab: (Tab) -> Void
    private let closeTimeout: TimeInterval
    private let statesProvider: @MainActor () -> [BrowserState]
    private let elapsedProvider: @MainActor (Int) -> [Int: Int64]
    private let kioskPreferenceProvider: () -> KioskArchivePreference

    init(storeProvider: @escaping () -> LocalStore? = { AccountController.shared.localDataAccount?.localStorage },
         closeTab: @escaping (Tab) -> Void = { $0.close(recordingUndo: false) },
         closeTimeout: TimeInterval = 15,
         statesProvider: @escaping @MainActor () -> [BrowserState] = { BrowserWindowControllersManager.shared.getAllWindows().map(\.browserState) },
         elapsedProvider: @escaping @MainActor (Int) -> [Int: Int64] = { windowId in
             Dictionary(uniqueKeysWithValues: SearchTabsChromiumProvider().snapshot(windowId: windowId).openTabs.map { (Int($0.tabId), $0.lastActiveElapsedMs) })
         },
         kioskPreferenceProvider: @escaping () -> KioskArchivePreference = { PhiPreferences.GeneralSettings.loadKioskArchivePreference() }) {
        self.storeProvider = storeProvider
        self.closeTab = closeTab
        self.closeTimeout = closeTimeout
        self.statesProvider = statesProvider
        self.elapsedProvider = elapsedProvider
        self.kioskPreferenceProvider = kioskPreferenceProvider
    }

    private var timer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var suspended = false
    private var scheduledCheck: DispatchWorkItem?
    private var checking = false
    private var preferencesByProfile: [String: TabArchivePreference] = [:]
    private var pendingTabIds = Set<Int>()
    private var restoringIds = Set<String>()
    private var activity: [String: (profileId: String, date: Date)] = [:]
    private var dirtyActivityKeys = Set<String>()
    private var activityStoreId: UUID?
    private var activityFlush: DispatchWorkItem?
    private var sleepTimes: [(date: Date, uptime: TimeInterval)] = []
    /// Kiosk activity is per window and in memory: a Kiosk is ephemeral, and its
    /// URL bucket would collide with tabs of the Space whose id it carries.
    private var kioskActivity: [Int: Date] = [:]
    private var createdTabs: [String: Tab] = [:]
    private var expectedCreations = Set<String>()
    /// Drafts whose tabs are still closing; readers hide them until the close settles.
    private(set) var closingArchiveIds = Set<String>()
    static let creationPrefix = "phi-archive-open:"
    /// Mirrored for the launch `user_defaults_snapshot`, which runs before the store loads.
    static let autoArchiveEnabledMirrorKey = "metrics.tabArchive.autoArchiveEnabled"

    func start() {
        guard timer == nil else { return }
        suspended = false
        setCheckInterval(TabArchivePreference.checkInterval)
        let center = NotificationCenter.default
        observers.append((center, center.addObserver(forName: LocalStore.tabArchivePreferenceChanged, object: nil, queue: .main) { [weak self] notification in
            let interval = notification.userInfo?["interval"] as? TabArchivePreference.Interval
            MainActor.assumeIsolated {
                if let interval, interval.checkInterval < TabArchivePreference.checkInterval {
                    self?.scheduleCheck(after: 0)
                } else {
                    self?.scheduleCheck()
                }
            }
        }))
        observers.append((center, center.addObserver(forName: KioskArchivePreference.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let interval = self.kioskPreferenceProvider().interval
                self.scheduleCheck(after: interval.checkInterval < TabArchivePreference.checkInterval ? 0 : 30)
            }
        }))
        // A Kiosk counts as in use while it is key; leaving it starts its idle time.
        observers.append((center, center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let controller = window?.windowController as? KioskBrowserWindowController else { return }
                self?.kioskActivity[controller.browserState.windowId] = Date()
            }
        }))
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteSleep() }
        }))
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck() }
        }))
        scheduleCheck()
    }

    func stop() {
        suspended = true
        timer?.invalidate()
        timer = nil
        scheduledCheck?.cancel()
        activityFlush?.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    private func setCheckInterval(_ interval: TimeInterval) {
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    private func scheduleCheck(after delay: TimeInterval = 30) {
        scheduledCheck?.cancel()
        let item = DispatchWorkItem { [weak self] in Task { @MainActor in await self?.check() } }
        scheduledCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func noteUse(_ tab: Tab?, in state: BrowserState, now: Date = Date()) {
        guard let tab, !state.isKioskWindow, (preferencesByProfile[state.profileId]?.interval ?? .off) != .off,
              isCurrent(state.localStore), eligible(tab, in: state), let url = tab.url else { return }
        resetActivityIfNeeded(for: state.localStore)
        setActivity(TabArchiveActivity.key(profileId: state.profileId, spaceId: state.spaceId, url: url),
                    profileId: state.profileId, date: now)
        activityFlush?.cancel()
        let store = state.localStore
        let flush = DispatchWorkItem { [weak self] in
            Task { @MainActor in await self?.flushActivity(to: store) }
        }
        activityFlush = flush
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: flush)
    }

    private func isCurrent(_ store: LocalStore) -> Bool {
        !suspended && storeProvider() === store &&
        store.getMainContext() != nil && !BrowserWindowControllersManager.shared.isGuestTransitionInteractionBlocked &&
        !ApplicationState.shared.isGuestAccountPromotionInProgress && !ApplicationState.shared.isGuestMigrationRecoveryInProgress
    }

    /// The account's Spaces as the core's read model holds them.
    @MainActor
    private static func spaces(of store: LocalStore) -> [Space] {
        SpaceManager.shared.storeSpaces(of: store.account)
    }

    private func normalTabIds(in state: BrowserState) -> Set<Int> {
        Set(state.agentTabInventory().filter { $0.kind == "normal" }.map(\.tab.guid))
    }

    /// Pass `normalTabIds` when checking many tabs of one window; building it walks all bookmarks.
    func eligible(_ tab: Tab, in state: BrowserState, normalTabIds: Set<Int>? = nil) -> Bool {
        if state.isKioskWindow { return kioskTab(in: state) === tab }
        guard !state.isIncognito, !state.isAgentSpace, !tab.isLentToAthena,
              state.windowController?.slot?.isAthenaSidebarHidden != true,
              let url = tab.url, TabArchiveRecord.isArchivableURL(url) || TabArchiveRecord.closesWithoutArchive(url),
              !tab.isPinned, !BrowserState.isAIChatId(tab.guidInLocalDB ?? ""),
              state.tabs.contains(where: { $0 === tab }) else { return false }
        return (normalTabIds ?? self.normalTabIds(in: state)).contains(tab.guid)
    }

    /// A Kiosk holds one page, so archiving it closes the window.
    private func kioskTab(in state: BrowserState) -> Tab? {
        guard let kiosk = state as? KioskBrowserState, !kiosk.isIncognito, kiosk.tabs.count == 1,
              let tab = kiosk.tabs.first, let url = tab.url, TabArchiveRecord.isArchivableURL(url),
              (kiosk.windowController as? KioskBrowserWindowController)?.isReplacingProfile != true else { return nil }
        return tab
    }

    /// The Space the Kiosk's Open in Space would use; it must belong to the Kiosk's Profile.
    private func kioskSourceSpace(of state: BrowserState, in store: LocalStore) -> Space? {
        let spaces = Self.spaces(of: store).filter { $0.profileId == state.profileId }
        let preferred = (state as? KioskBrowserState)?.preferredSpaceId
        return spaces.first { $0.spaceId == preferred } ?? spaces.first { $0.spaceId == state.spaceId }
            ?? spaces.first { !SpaceManager.isIncognitoSpaceId($0.spaceId) && !AgentSpaceManager.shared.isAgentSpace($0.spaceId) }
    }

    func unit(for tab: Tab, in state: BrowserState) -> [Tab] {
        guard let split = state.splitGroup(forTabId: tab.guid) else { return [tab] }
        return split.tabIds.compactMap { id in state.tabs.first { $0.guid == id } }
    }

    func protected(_ tab: Tab, in state: BrowserState) -> Bool {
        // A Kiosk's only tab is always active; the window being key is what marks use.
        let inUse = state.isKioskWindow
            ? state.windowController?.window?.isKeyWindow == true && NSApp.isActive
            : tab.isActive
        return inUse || tab.isCurrentlyAudible || tab.isCapturingAudio || tab.isCapturingVideo ||
        tab.isCapturingWindow || tab.isCapturingDisplay || tab.isCapturingTab ||
        tab.isBeingMirrored || tab.isSharingScreen || tab.isInContentFullscreen ||
        tab.isPairedChatGenerating || AgentAnimationManager.shared.isActive(for: tab.guid)
    }

    /// Saves a pending record, closes the tab (or its whole split), then commits
    /// the record. An automatic archive must still be due after the draft is saved.
    @discardableResult
    func archive(_ tab: Tab, in state: BrowserState, reason: TabArchiveRecord.Reason = .autoArchived) -> Bool {
        startArchive(tab, in: state, reason: reason) != nil
    }

    /// Returns the committed pane count when the close settles, or zero on failure.
    private func startArchive(_ tab: Tab, in state: BrowserState,
                              reason: TabArchiveRecord.Reason) -> Task<Int, Never>? {
        let store = state.localStore
        let split = state.splitGroup(forTabId: tab.guid)
        let members = unit(for: tab, in: state)
        let normal = normalTabIds(in: state)
        // The window mirror can briefly be missing a pane during a membership change.
        guard split == nil || split?.paneCount == members.count,
              !members.isEmpty, members.allSatisfy({ eligible($0, in: state, normalTabIds: normal) }),
              members.allSatisfy({ TabArchiveRecord.isArchivableURL($0.url ?? "") }),
              !members.contains(where: { pendingTabIds.contains($0.guid) || protected($0, in: state) }),
              isCurrent(store) else { return nil }
        let space = state.isKioskWindow ? kioskSourceSpace(of: state, in: store)
            : Self.spaces(of: store).first { $0.spaceId == state.spaceId }
        guard space != nil || !state.isKioskWindow else { return nil }
        let record = TabArchiveRecord(id: UUID().uuidString, archivedAt: Date(),
            lastActiveAt: lastActiveAt(of: members, in: state), sourceProfileId: state.profileId,
            sourceSpaceId: space?.spaceId ?? state.spaceId, sourceSpaceName: space?.name ?? state.spaceId,
            fromKiosk: state.isKioskWindow, reason: reason,
            members: members.map { .init(url: $0.url ?? "", title: $0.title) },
            splitLayout: split?.layout.rawValue, splitRatio: split?.pairRatio,
            splitFractions: members.count > 2 ? split?.fractions : nil)
        let ids = Set(members.map(\.guid))
        pendingTabIds.formUnion(ids)
        closingArchiveIds.insert(record.id)
        return Task { [self, state] in
            defer {
                pendingTabIds.subtract(ids)
                closingArchiveIds.remove(record.id)
                NotificationCenter.default.post(name: LocalStore.tabArchiveChanged, object: store)
            }
            do {
                try await store.saveTabArchive(record, pending: true)
                let preference = reason == .autoArchived ? try await store.tabArchivePreferences()[state.profileId] : nil
                guard isCurrent(store), members.allSatisfy({ eligible($0, in: state) }),
                      zip(members, record.members).allSatisfy({ $0.url == $1.url }),
                      state.splitGroup(forTabId: tab.guid) == split,
                      !members.contains(where: { protected($0, in: state) }),
                      reason == .manuallyArchived || (record.lastActiveAt != nil && record.lastActiveAt ==
                          dueActivityDate(for: members, in: state, preference: preference, now: Date())) else {
                    try await store.removeTabArchives(ids: [record.id])
                    return 0
                }
                if state.isKioskWindow {
                    // A Kiosk archive is silent: closing it must not hand focus back to the opener app.
                    // TODO: Chromium activates a Kiosk whose page shows a beforeunload prompt, so that
                    // close is not silent yet.
                    (state.windowController as? KioskBrowserWindowController)?.keepFocusInPhiOnClose()
                }
                for member in members { closeTab(member) }
                try await waitUntil(timeout: closeTimeout, paused: { state.windowController?.window?.attachedSheet != nil }) {
                    !state.tabs.contains { ids.contains($0.guid) }
                        || (state.isKioskWindow && !self.statesProvider().contains { $0 === state })
                }
                try await store.saveTabArchive(record, pending: false)
                return members.count
            } catch {
                AppLogWarn("[TabArchive] archive incomplete; keeping recoverable data")
                // A refused close (beforeunload) keeps the tab and drops the draft.
                // Reopen missing panes in their original slots beside the survivors.
                let survivors = members.filter { member in state.tabs.contains { $0 === member } }
                if survivors.count == members.count {
                    try? await store.removeTabArchives(ids: [record.id])
                } else if !survivors.isEmpty, isCurrent(store) {
                    var reopened: [Tab] = []
                    do {
                        var repaired: [Tab] = []
                        for (index, member) in members.enumerated() {
                            if survivors.contains(where: { $0 === member }) { repaired.append(member) }
                            else {
                                let tab = try await create(record.members[index], in: state)
                                reopened.append(tab)
                                repaired.append(tab)
                            }
                        }
                        try await formSplit(record, tabs: repaired, in: state, survivingSplitId: split?.id)
                    } catch {
                        for tab in reopened { tab.webContentWrapper?.close() }
                        AppLogWarn("[TabArchive] could not re-form a partially closed split")
                        return 0
                    }
                    try? await store.removeTabArchives(ids: [record.id])
                }
                return 0
            }
        }
    }

    func noteSleep(now: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        sleepTimes.removeAll { now.timeIntervalSince($0.date) > TabArchivePreference.activityRetention }
        sleepTimes.append((now, uptime))
    }

    // Chromium TimeTicks and systemUptime pause during sleep. Convert using the
    // first sleep after the event, before any subsequent sleeps skew the date.
    private func nativeActivityDate(elapsedMs: Int64, now: Date, uptime: TimeInterval) -> Date {
        let elapsed = Double(max(0, elapsedMs)) / 1000
        let eventUptime = uptime - elapsed
        if let sleep = sleepTimes.first(where: { $0.uptime >= eventUptime }) {
            return sleep.date.addingTimeInterval(eventUptime - sleep.uptime)
        }
        return now.addingTimeInterval(-elapsed)
    }

    func check(now: Date = Date(), uptime: TimeInterval? = nil) async {
        guard !checking, let store = storeProvider(), isCurrent(store) else { return }
        checking = true
        defer { checking = false }
        do {
            let preferences = try await store.tabArchivePreferences()
            guard isCurrent(store) else { return }
            preferencesByProfile = preferences
            Self.mirrorAutoArchiveEnabled(preferences.values.contains { $0.interval != .off })
            if timer != nil {
                let shortest = (preferences.values.map(\.interval.checkInterval)
                    + [kioskPreferenceProvider().interval.checkInterval]).min()
                setCheckInterval(shortest ?? TabArchivePreference.checkInterval)
            }
            resetActivityIfNeeded(for: store)
            let liveStates = statesProvider().filter { $0.localStore === store }
            let states = liveStates.filter { state in
                guard !state.isKioskWindow, let preference = preferences[state.profileId] else { return false }
                return preference.interval != .off
            }
            let kioskStates = kioskPreferenceProvider().interval == .off ? [] : liveStates.filter(\.isKioskWindow)
            var units: [(state: BrowserState, members: [Tab], archivable: Bool)] = []
            for state in states {
                let normal = normalTabIds(in: state)
                var visited = Set<Int>()
                for tab in state.tabs where !visited.contains(tab.guid) && eligible(tab, in: state, normalTabIds: normal) {
                    let members = unit(for: tab, in: state)
                    visited.formUnion(members.map(\.guid))
                    let eligibleMembers = members.filter { eligible($0, in: state, normalTabIds: normal) }
                    units.append((state, eligibleMembers, eligibleMembers.count == members.count))
                }
            }
            let keys = Set(units.flatMap { unit in unit.members.map { activityKey($0, in: unit.state) } })
            let saved = try await store.tabArchiveActivity(keys: keys.subtracting(activity.keys))
            guard isCurrent(store) else { return }
            // Do not treat the first insertions of a restore burst as idle
            // tabs. The startup/wake debounce precedes this scan.
            var elapsedByWindow: [Int: [Int: Int64]] = [:]
            for unit in units {
                let state = unit.state
                let elapsedById = elapsedByWindow[state.windowId] ?? elapsedProvider(state.windowId)
                elapsedByWindow[state.windowId] = elapsedById
                let sampleUptime = uptime ?? ProcessInfo.processInfo.systemUptime
                for member in unit.members {
                    let key = activityKey(member, in: state)
                    let previous = activity[key]?.date ?? saved[key] ?? now
                    let lastUse: Date
                    // Unknown Chromium timing is not evidence of idleness.
                    if !protected(member, in: state), let elapsed = elapsedById[member.guid], elapsed != Int64.max {
                        lastUse = max(previous, nativeActivityDate(elapsedMs: elapsed, now: now, uptime: sampleUptime))
                    } else {
                        lastUse = now
                    }
                    setActivity(key, profileId: state.profileId, date: min(now, lastUse))
                }
            }
            kioskActivity = kioskActivity.filter { windowId, _ in kioskStates.contains { $0.windowId == windowId } }
            var kioskUnits: [(state: BrowserState, tab: Tab)] = []
            for state in kioskStates {
                guard let tab = kioskTab(in: state) else { continue }
                let elapsedById = elapsedByWindow[state.windowId] ?? elapsedProvider(state.windowId)
                elapsedByWindow[state.windowId] = elapsedById
                // The first observation starts the idle time. Missing Chromium timing does not
                // postpone a Kiosk: leaving its key window already records its last use.
                var lastUse = kioskActivity[state.windowId] ?? now
                if protected(tab, in: state) {
                    lastUse = now
                } else if let elapsed = elapsedById[tab.guid], elapsed != Int64.max {
                    lastUse = max(lastUse, now.addingTimeInterval(-Double(max(0, elapsed)) / 1000))
                }
                kioskActivity[state.windowId] = min(now, lastUse)
                kioskUnits.append((state, tab))
            }
            // Finish collecting activity before selecting candidates: an active
            // duplicate URL must protect every tab sharing its activity bucket.
            var batches: [String: [(state: BrowserState, result: Task<Int, Never>)]] = [:]
            for unit in units where unit.archivable {
                guard let first = unit.members.first, !unit.members.contains(where: { protected($0, in: unit.state) }),
                      dueActivityDate(for: unit.members, in: unit.state, preference: preferences[unit.state.profileId], now: now) != nil else { continue }
                let discarded = unit.members.filter { TabArchiveRecord.closesWithoutArchive($0.url ?? "") }
                if !discarded.isEmpty {
                    discard(discarded, in: unit.state, rescan: discarded.count < unit.members.count)
                    continue
                }
                if let result = startArchive(first, in: unit.state, reason: .autoArchived) {
                    batches[unit.state.profileId, default: []].append((unit.state, result))
                }
            }
            for unit in kioskUnits {
                guard !protected(unit.tab, in: unit.state),
                      dueActivityDate(for: [unit.tab], in: unit.state, preference: nil, now: now) != nil,
                      let result = startArchive(unit.tab, in: unit.state, reason: .autoArchived) else { continue }
                batches[unit.state.profileId, default: []].append((unit.state, result))
            }
            for (profileId, batch) in batches {
                // A beforeunload sheet in one Profile must not block later scans or other Profiles.
                Task {
                    var count = 0
                    for unit in batch { count += await unit.result.value }
                    guard count > 0, isCurrent(store) else { return }
                    let windows = statesProvider().filter {
                        $0.localStore === store && $0.profileId == profileId &&
                        !$0.isIncognito && !$0.isKioskWindow && !$0.isAgentSpace
                    }
                    let active = BrowserWindowControllersManager.shared.getActiveWindowState()
                    let target = windows.first { $0 === active }
                        ?? windows.first { $0.windowController?.isPresentedOrLegacy == true }
                        ?? windows.first { state in batch.contains { $0.state === state } }
                    if let target {
                        OverlayToastCenter.shared.showAutoArchivedTabs(count, in: target)
                    }
                }
            }
            await flushActivity(to: store)
            try await store.pruneTabArchiveActivity(before: now.addingTimeInterval(-TabArchivePreference.activityRetention))
        } catch { AppLogWarn("[TabArchive] scheduled check failed") }
    }

    /// Closes due tabs that never get an entry. Their split partners archive on the follow-up scan.
    private func discard(_ tabs: [Tab], in state: BrowserState, rescan: Bool) {
        let ids = Set(tabs.map(\.guid))
        guard isCurrent(state.localStore), pendingTabIds.isDisjoint(with: ids) else { return }
        pendingTabIds.formUnion(ids)
        for tab in tabs { closeTab(tab) }
        Task { [self, state] in
            defer { pendingTabIds.subtract(ids) }
            do {
                try await waitUntil(timeout: closeTimeout, paused: { state.windowController?.window?.attachedSheet != nil }) {
                    !state.tabs.contains { ids.contains($0.guid) }
                }
                if rescan { scheduleCheck(after: 0) }
            } catch {
                AppLogWarn("[TabArchive] discarded tab close did not settle")
            }
        }
    }

    private func activityKey(_ tab: Tab, in state: BrowserState) -> String {
        TabArchiveActivity.key(profileId: state.profileId, spaceId: state.spaceId, url: tab.url ?? "")
    }

    private static func mirrorAutoArchiveEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: autoArchiveEnabledMirrorKey) as? Bool != enabled else { return }
        defaults.set(enabled, forKey: autoArchiveEnabledMirrorKey)
    }

    private func resetActivityIfNeeded(for store: LocalStore) {
        guard activityStoreId != store.identifier else { return }
        activity.removeAll()
        dirtyActivityKeys.removeAll()
        activityStoreId = store.identifier
    }

    private func setActivity(_ key: String, profileId: String, date: Date) {
        guard activity[key]?.date != date else { return }
        activity[key] = (profileId, date)
        dirtyActivityKeys.insert(key)
    }

    private func flushActivity(to store: LocalStore) async {
        guard isCurrent(store), activityStoreId == store.identifier, !dirtyActivityKeys.isEmpty else { return }
        let updates = dirtyActivityKeys.reduce(into: [String: (profileId: String, date: Date)]()) { result, key in
            result[key] = activity[key]
        }
        dirtyActivityKeys.removeAll()
        do { try await store.saveTabArchiveActivity(updates) }
        catch {
            if activityStoreId == store.identifier { dirtyActivityKeys.formUnion(updates.keys) }
            AppLogWarn("[TabArchive] could not save tab activity")
        }
    }

    private func lastActiveAt(of members: [Tab], in state: BrowserState) -> Date? {
        if state.isKioskWindow { return kioskActivity[state.windowId] }
        guard activityStoreId == state.localStore.identifier else { return nil }
        let dates = members.compactMap { activity[activityKey($0, in: state)]?.date }
        guard dates.count == members.count else { return nil }
        return dates.max()
    }

    private func dueActivityDate(for members: [Tab], in state: BrowserState,
                                 preference: TabArchivePreference?, now: Date) -> Date? {
        guard let latest = lastActiveAt(of: members, in: state) else { return nil }
        let due = state.isKioskWindow
            ? kioskPreferenceProvider().isDue(lastUsedAt: latest, now: now)
            : preference?.isDue(lastUsedAt: latest, now: now) == true
        return due ? latest : nil
    }

    func didCreate(_ tab: Tab, marker: String) {
        guard expectedCreations.contains(marker) else {
            DispatchQueue.main.async { tab.webContentWrapper?.close() }
            return
        }
        createdTabs[marker] = tab
    }

    private func create(_ member: TabArchiveRecord.Member, in state: BrowserState) async throws -> Tab {
        guard isCurrent(state.localStore) else { throw ArchiveError.unavailable }
        let marker = Self.creationPrefix + UUID().uuidString
        expectedCreations.insert(marker)
        defer { expectedCreations.remove(marker); createdTabs.removeValue(forKey: marker) }
        state.createTab(member.url, customGuid: marker, focusAfterCreate: false)
        try await waitUntil(timeout: 10) { self.createdTabs[marker] != nil }
        guard let tab = createdTabs[marker], state.tabs.contains(where: { $0 === tab }) else { throw ArchiveError.unavailable }
        return tab
    }

    private func formSplit(_ record: TabArchiveRecord, tabs: [Tab], in state: BrowserState,
                           survivingSplitId: String? = nil) async throws {
        guard isCurrent(state.localStore), tabs.allSatisfy({ tab in state.tabs.contains { $0 === tab } }) else { throw ArchiveError.unavailable }
        guard tabs.count > 1 else { return }
        let ids = tabs.map(\.guid)
        let id: String
        if let survivingSplitId, let group = state.splitGroup(forId: survivingSplitId) {
            // Closing one pane of a wider split can leave a live split of two or more.
            var order = group.tabIds
            guard order == ids.filter({ order.contains($0) }), !group.isPinned,
                  !state.splitBookmarkBindings.values.contains(group.id) else { throw ArchiveError.unavailable }
            id = group.id
            for (slot, tabId) in ids.enumerated() where !order.contains(tabId) {
                guard isCurrent(state.localStore), state.splitGroup(forId: id)?.tabIds == order,
                      state.addTabToSplit(id, tabId: tabId, slot: slot) else { throw ArchiveError.unavailable }
                order.insert(tabId, at: slot)
                try await waitUntil(timeout: 5) { state.splitGroup(forId: id)?.tabIds == order }
            }
        } else {
            guard let layout = record.splitLayout.flatMap(SplitLayout.init(rawValue:)),
                  let splitId = state.createSplit(tabIds: ids, layout: layout) else { throw ArchiveError.unavailable }
            id = splitId
            try await waitUntil(timeout: 5) { state.splitGroup(forId: id)?.tabIds == ids }
        }
        state.updateSplitFractions(id, fractions: record.paneFractions)
    }

    /// Restores the entries into one Space in a single Chromium batch and removes each
    /// entry whose tabs and split landed. An entry that did not land whole keeps its
    /// record and loses only the tabs this call created. Returns the restored entry IDs.
    func restore(archiveIds: [String], store: LocalStore, targetSpaceId spaceId: String) async throws -> Set<String> {
        let requested = archiveIds.filter { !restoringIds.contains($0) && !closingArchiveIds.contains($0) }
        guard isCurrent(store), !requested.isEmpty else { throw ArchiveError.unavailable }
        restoringIds.formUnion(requested)
        defer { restoringIds.subtract(requested) }
        var records: [TabArchiveRecord] = []
        for id in requested {
            if let record = try await store.tabArchive(id: id) { records.append(record) }
        }
        guard isCurrent(store), let profileId = records.first?.sourceProfileId,
              records.allSatisfy({ $0.sourceProfileId == profileId }) else { throw ArchiveError.unavailable }
        guard Self.spaces(of: store).contains(where: { $0.spaceId == spaceId && $0.profileId == profileId }),
              !AgentSpaceManager.shared.isAgentSpace(spaceId) else { throw ArchiveError.destinationMissing }
        let windowId: Int = try await withCheckedThrowingContinuation { continuation in
            SpaceManager.shared.openWindow(forSpaceId: spaceId, activate: true) { id, _, _ in
                if let id { continuation.resume(returning: id) }
                else { continuation.resume(throwing: ArchiveError.destinationMissing) }
            }
        }
        guard isCurrent(store), let state = BrowserWindowControllersManager.shared.getBrowserState(for: windowId),
              state.localStore === store, state.profileId == profileId, state.spaceId == spaceId else { throw ArchiveError.unavailable }

        var order: [[AnyHashable: Any]] = []
        var splits: [[AnyHashable: Any]] = []
        let keysByRecord = records.enumerated().map { index, record in
            let keys = record.members.indices.map { "\(index):\($0)" }
            order += zip(keys, record.members).map { key, member in ["key": key, "url": member.url, "title": member.title] }
            if keys.count > 1 {
                splits.append(["keys": keys, "layout": record.splitLayout ?? "", "fractions": record.paneFractions])
            }
            return keys
        }
        if state.opensNewTabsAtTop, let firstTab = state.normalTabs.first {
            order.append(["tabId": firstTab.guid])
        }
        let restored = state.restoreTabs(order: order, groups: [], splits: splits, loadInBackground: true)
        // An entry missing a page never counts as restored; its other pages are still closed.
        let units = zip(records, keysByRecord).map { record, keys in
            (record: record, ids: keys.compactMap { restored[$0] }, complete: keys.allSatisfy { restored[$0] != nil })
        }
        // Chromium skips a split it cannot form; an entry's panes must land as one split.
        let landed: ([Int]) -> Bool = { ids in
            ids.allSatisfy { id in state.tabs.contains { $0.guid == id } }
                && (ids.count == 1 || state.splitGroup(forTabId: ids[0])?.tabIds == ids)
        }
        try? await waitUntil(timeout: 5) { units.allSatisfy { !$0.complete || landed($0.ids) } }
        let current = isCurrent(store) && state.spaceId == spaceId && state.profileId == profileId
        let succeeded = current ? units.filter { $0.complete && landed($0.ids) } : []
        let succeededIds = Set(succeeded.map(\.record.id))
        let bridge = ChromiumLauncher.sharedInstance().bridge
        func close(_ ids: [Int]) {
            guard !ids.isEmpty else { return }
            bridge?.closeTabs(withWindowId: Int64(state.windowId), tabIds: ids.map { NSNumber(value: $0) })
        }
        close(units.filter { !succeededIds.contains($0.record.id) }.flatMap(\.ids))
        guard let first = succeeded.first?.ids.first else { return [] }
        _ = bridge?.activateSearchTab(withTabId: Int64(first), windowId: Int64(state.windowId))
        do {
            try await store.removeTabArchives(ids: succeededIds)
        } catch {
            close(succeeded.flatMap(\.ids))
            throw error
        }
        return succeededIds
    }

    private func waitUntil(timeout: TimeInterval, paused: () -> Bool = { false }, condition: @escaping () -> Bool) async throws {
        var remaining = timeout
        var previous = ProcessInfo.processInfo.systemUptime
        while !condition() {
            let now = ProcessInfo.processInfo.systemUptime
            if !paused() { remaining -= now - previous }
            previous = now
            guard remaining > 0 else { throw ArchiveError.unavailable }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    enum ArchiveError: Error { case unavailable, destinationMissing }
}
