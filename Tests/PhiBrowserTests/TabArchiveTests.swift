// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Combine
import SwiftData
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class TabArchiveTests: XCTestCase {
    private var accounts: [Account] = []
    private var directories: [URL] = []

    override func tearDown() async throws {
        for account in accounts { try await account.localStorage.closeForAccountDirectoryRemoval() }
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        accounts.removeAll()
        directories.removeAll()
        await CoreBackedStore.closeAll()
    }

    /// A store whose Spaces live in the data core (step T): the archive's
    /// Space checks read the core's read model on the data core's
    /// integration branch. Answers the store and each key's Space ID.
    private func coreStore(spaces keys: [String]) async throws -> (LocalStore, [String: String]) {
        let core = try await CoreBackedStore.make()
        let ids = try await core.seedSpaces(keys)
        return (core.store, ids)
    }

    private func store() throws -> LocalStore {
        let account = Account(userID: "tab-archive-tests-\(UUID().uuidString)")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories += [directory, account.userDataStorage]
        account.localStorage = LocalStore(account: account, storeDirectoryURL: directory, presentsCompatibilityAlerts: false)
        accounts.append(account)
        XCTAssertNotNil(account.localStorage.getMainContext())
        return account.localStorage
    }

    private func record(id: String = UUID().uuidString, profile: String = "Default", space: String = "space-a", split: Bool = false) -> TabArchiveRecord {
        TabArchiveRecord(id: id, archivedAt: Date(timeIntervalSince1970: 1000), sourceProfileId: profile,
            sourceSpaceId: space, sourceSpaceName: "Research", fromKiosk: false,
            members: split ? [.init(url: "https://a.example/", title: "A"), .init(url: "https://b.example/", title: "B")]
                           : [.init(url: "https://a.example/", title: "A")],
            splitLayout: split ? "horizontal" : nil, splitRatio: split ? 0.35 : nil)
    }

    func testArchiveReasonCanBeQueriedWithoutDecodingPayload() async throws {
        let store = try store()
        let automatic = record()
        var manual = record()
        try await store.saveTabArchive(automatic, pending: false)
        try await store.saveTabArchive(manual, pending: true)
        manual.reason = .manuallyArchived
        try await store.saveTabArchive(manual, pending: false)

        let context = try XCTUnwrap(store.getMainContext())
        let automaticRows = try context.fetch(FetchDescriptor<TabArchiveModel>(
            predicate: #Predicate { $0.reason == "autoArchived" }))
        let manualRows = try context.fetch(FetchDescriptor<TabArchiveModel>(
            predicate: #Predicate { $0.reason == "manuallyArchived" }))
        XCTAssertEqual(automaticRows.map(\.id), [automatic.id])
        XCTAssertEqual(manualRows.map(\.id), [manual.id])
        let manualRow = try XCTUnwrap(manualRows.first)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: manualRow.payload) as? [String: Any])
        XCTAssertNil(payload["reason"])

        let saved = try await store.tabArchive(id: manual.id)
        XCTAssertEqual(saved, manual)
        let listed = try await store.tabArchives()
        XCTAssertEqual(listed.first { $0.record.id == manual.id }?.record, manual)
    }

    func testPendingArchiveIsDurableButNotListedAsCompleted() async throws {
        let store = try store()
        let split = record(split: true)
        try await store.saveTabArchive(split, pending: true)
        let visible = try await store.tabArchives()
        XCTAssertTrue(visible.isEmpty)
        let recovery = try await store.tabArchives(includePending: true)
        XCTAssertEqual(recovery.map(\.record), [split])
        XCTAssertTrue(try XCTUnwrap(recovery.first).pending)
        try await store.saveTabArchive(split, pending: false)
        let committed = try await store.tabArchives()
        XCTAssertEqual(committed.map(\.record), [split])
        XCTAssertEqual(committed.first?.record.members.count, 2)
        XCTAssertEqual(committed.first?.record.splitRatio, 0.35)
    }

    func testArchiveCommitIsIdempotentButSameURLClosesRemainDistinct() async throws {
        let store = try store()
        let first = record()
        let second = record()
        try await store.saveTabArchive(first, pending: true)
        try await store.saveTabArchive(first, pending: false)
        try await store.saveTabArchive(first, pending: false)
        try await store.saveTabArchive(second, pending: false)
        let saved = try await store.tabArchives()
        XCTAssertEqual(Set(saved.map { $0.record.id }), [first.id, second.id])
    }

    func testProfileDeletionOnlyRemovesItsArchivePreferencesAndActivity() async throws {
        let store = try store()
        let a = record(profile: "a")
        let b = record(profile: "b")
        for row in [a, b] { try await store.saveTabArchive(row, pending: false) }
        try await store.setTabArchivePreference(profileId: "a", interval: .twelveHours)
        try await store.setTabArchivePreference(profileId: "b", interval: .oneDay)
        try await store.saveTabArchiveActivity(["a-key": ("a", Date()), "b-key": ("b", Date())])
        // The archive cleanup that the app's Profile deletion runs.
        try await store.deleteTabArchiveData(profileId: "a")
        let saved = try await store.tabArchives()
        let preferences = try await store.tabArchivePreferences()
        let activity = try await store.tabArchiveActivity(keys: ["a-key", "b-key"])
        XCTAssertEqual(saved.map(\.record), [b])
        XCTAssertEqual(Set(preferences.keys), ["b"])
        XCTAssertEqual(Set(activity.keys), ["b-key"])
    }

    func testArchiveDeletionDoesNotDeleteOtherEntriesOrSettings() async throws {
        let store = try store()
        let a = record()
        let b = record()
        try await store.saveTabArchive(a, pending: false)
        try await store.saveTabArchive(b, pending: false)
        try await store.setTabArchivePreference(profileId: "Default", interval: .oneDay)
        try await store.removeTabArchives(ids: [a.id])
        let saved = try await store.tabArchives()
        let preferences = try await store.tabArchivePreferences()
        XCTAssertEqual(saved.map(\.record), [b])
        XCTAssertEqual(preferences["Default"]?.interval, .oneDay)
    }

    func testProfilesDefaultOffAndFirstEnableStartsGracePeriod() async throws {
        let store = try store()
        let initial = try await store.tabArchivePreferences()
        XCTAssertTrue(initial.isEmpty)
        let now = Date(timeIntervalSince1970: 100000)
        try await store.setTabArchivePreference(profileId: "a", interval: .twelveHours, now: now)
        let enabled = try await store.tabArchivePreferences()
        let preference = try XCTUnwrap(enabled["a"])
        XCTAssertFalse(preference.isDue(lastUsedAt: .distantPast, now: now))
        XCTAssertFalse(preference.isDue(lastUsedAt: .distantPast, now: now.addingTimeInterval(43199)))
        XCTAssertTrue(preference.isDue(lastUsedAt: .distantPast, now: now.addingTimeInterval(43200)))
        try await store.setTabArchivePreference(profileId: "a", interval: .off)
        let disabled = try await store.tabArchivePreferences()
        XCTAssertFalse(try XCTUnwrap(disabled["a"]).isDue(lastUsedAt: .distantPast, now: .distantFuture))
    }

    func testActivityNeverMovesBackwardAndSeparatesProfileAndSpace() async throws {
        let store = try store()
        let key = TabArchiveActivity.key(profileId: "p", spaceId: "s", url: "https://a.example")
        XCTAssertNotEqual(key, TabArchiveActivity.key(profileId: "other", spaceId: "s", url: "https://a.example"))
        XCTAssertNotEqual(key, TabArchiveActivity.key(profileId: "p", spaceId: "other", url: "https://a.example"))
        let date = Date()
        try await store.saveTabArchiveActivity([key: ("p", date)])
        try await store.saveTabArchiveActivity([key: ("p", date.addingTimeInterval(-100))])
        let saved = try await store.tabArchiveActivity(keys: [key])
        XCTAssertEqual(saved[key], date)
    }

    func testActivityPruneKeepsRecentRows() async throws {
        let store = try store()
        let now = Date()
        try await store.saveTabArchiveActivity(["old": ("p", now.addingTimeInterval(-TabArchivePreference.activityRetention - 60)),
                                                "recent": ("p", now)])
        try await store.pruneTabArchiveActivity(before: now.addingTimeInterval(-TabArchivePreference.activityRetention))
        let saved = try await store.tabArchiveActivity(keys: ["old", "recent"])
        XCTAssertEqual(Set(saved.keys), ["recent"])
    }

    func testArchiveQueriesAreScopedToProfile() async throws {
        let store = try store()
        let a = record(profile: "a")
        let b = record(profile: "b")
        for row in [a, b] { try await store.saveTabArchive(row, pending: false) }
        let scoped = try await store.tabArchives(profileId: "a")
        XCTAssertEqual(scoped.map(\.record), [a])
        let existing = try await store.existingTabArchiveIds([a.id, b.id], profileId: "a")
        XCTAssertEqual(existing, [a.id])
        let removed = try await store.removeTabArchives(ids: [a.id, b.id], profileId: "a")
        XCTAssertEqual(removed, [a.id])
        let remaining = try await store.tabArchives()
        XCTAssertEqual(remaining.map(\.record), [b])
    }

    func testRiskyAndEmptyLocalPagesCloseWithoutEntry() {
        let discarded = ["chrome://conversation/123", "phi://conversation/123", "chrome://newtab/", "phi://newtab",
                         "about:blank", "javascript:alert(1)", "data:text/html,hi", "blob:https://a.example/1",
                         "chrome://quit/", "chrome://restart", "chrome://crash/rust", "chrome://kill/",
                         "phi://settings/resetProfileSettings", "chrome://settings/clearBrowserData"]
        for url in discarded {
            XCTAssertTrue(TabArchiveRecord.closesWithoutArchive(url), url)
            XCTAssertFalse(TabArchiveRecord.isArchivableURL(url), url)
        }
        let archivable = ["https://example.com/path", "file:///tmp/example.html", "chrome://settings/",
                          "phi://settings/appearance", "chrome://crashes/", "chrome://extensions/",
                          "chrome-extension://abcdefghijklmnop/options.html", "phi://history/archived"]
        for url in archivable {
            XCTAssertTrue(TabArchiveRecord.isArchivableURL(url), url)
            XCTAssertFalse(TabArchiveRecord.closesWithoutArchive(url), url)
        }
        XCTAssertFalse(TabArchiveRecord.isArchivableURL("https:"))
        XCTAssertFalse(TabArchiveRecord.closesWithoutArchive("https:"))
    }

    func testSplitRetainsOrderedMembersAndLayoutThroughSerialization() throws {
        let original = record(split: true)
        let decoded = try JSONDecoder().decode(TabArchiveRecord.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.members.map(\.title), ["A", "B"])
        XCTAssertEqual(decoded.splitLayout, "horizontal")
        XCTAssertNil(decoded.lastActiveAt)
        XCTAssertNil(decoded.splitFractions)
        XCTAssertEqual(decoded.paneFractions, [0.35, 0.65])
        XCTAssertTrue(decoded.isValid)
    }

    func testShortIntervalsAreRestrictedToDevelopmentBuilds() {
        typealias Interval = TabArchivePreference.Interval
        #if DEBUG || NIGHTLY_BUILD
        XCTAssertEqual(Interval(rawValue: -15), .fifteenSeconds)
        XCTAssertEqual(Interval(rawValue: 1), .oneMinute)
        XCTAssertEqual(Interval.fifteenSeconds.checkInterval, 15)
        XCTAssertEqual(Interval.oneMinute.checkInterval, 60)
        XCTAssertEqual(TabArchivePreference.checkInterval, 60)
        #else
        XCTAssertNil(Interval(rawValue: -15))
        XCTAssertNil(Interval(rawValue: 1))
        XCTAssertEqual(TabArchivePreference.checkInterval, 300)
        #endif
    }

    #if DEBUG || NIGHTLY_BUILD
    func testOneMinuteThresholdDoesNotArchiveEarlyOrOnClockRollback() {
        let start = Date(timeIntervalSince1970: 1000)
        let preference = TabArchivePreference(interval: .oneMinute, enabledAt: start)
        XCTAssertFalse(preference.isDue(lastUsedAt: start, now: start.addingTimeInterval(59)))
        XCTAssertTrue(preference.isDue(lastUsedAt: start, now: start.addingTimeInterval(60)))
        XCTAssertFalse(preference.isDue(lastUsedAt: start, now: start.addingTimeInterval(-60)))
    }

    func testFifteenSecondsRoundTripsAndDoesNotArchiveEarly() async throws {
        let store = try store()
        let state = state(in: store)
        let start = Date().addingTimeInterval(-60)
        try await store.setTabArchivePreference(profileId: state.profileId, interval: .fifteenSeconds, now: start)
        let preferences = try await store.tabArchivePreferences()
        let preference = try XCTUnwrap(preferences[state.profileId])
        XCTAssertEqual(preference.interval, .fifteenSeconds)
        XCTAssertFalse(preference.isDue(lastUsedAt: start, now: start.addingTimeInterval(-1)))
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
            state.tabs.removeAll { $0 === tab }
        }, statesProvider: { [state] }, elapsedProvider: { _ in [900101: 120_000] })
        await coordinator.check(now: start)
        await coordinator.check(now: start.addingTimeInterval(14.99))
        XCTAssertTrue(coordinator.closingArchiveIds.isEmpty)
        await coordinator.check(now: start.addingTimeInterval(15))
        try await settle(coordinator)
        XCTAssertTrue(state.tabs.isEmpty)
        let records = try await store.tabArchives()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.record.lastActiveAt, start)
    }
    #endif

    func testIdleTabCountsSleepEvenWhenLastUseWasBetweenScans() async throws {
        let store = try store()
        let state = state(in: store)
        let lastUse = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let firstScan = lastUse.addingTimeInterval(-60)
        try await store.setTabArchivePreference(profileId: state.profileId, interval: .twelveHours, now: firstScan)
        var elapsedMs: Int64 = 0
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
            state.tabs.removeAll { $0 === tab }
        }, statesProvider: { [state] }, elapsedProvider: { _ in [900101: elapsedMs] })

        await coordinator.check(now: firstScan, uptime: 940)
        // Last native activity at uptime 1000, then two awake hours and ten asleep.
        coordinator.noteSleep(now: lastUse.addingTimeInterval(7200), uptime: 8200)
        elapsedMs = 7_200_000
        await coordinator.check(now: lastUse.addingTimeInterval(43200), uptime: 8200)
        try await settle(coordinator)
        XCTAssertTrue(state.tabs.isEmpty)
        let archives = try await store.tabArchives()
        XCTAssertEqual(archives.first?.record.lastActiveAt, lastUse)
    }

    func testEachTabCountsOnlySleepAfterItsLastActivity() async throws {
        let store = try store()
        let state = state(in: store, split: true)
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        try await store.setTabArchivePreference(profileId: state.profileId, interval: .twelveHours, now: start)
        var elapsed: [Int: Int64] = [900101: 0, 900102: 0]
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Recent split closed") },
            statesProvider: { [state] }, elapsedProvider: { _ in elapsed })
        await coordinator.check(now: start, uptime: 1000)
        // Two five-hour sleeps. The second pane was used between them, then again after waking.
        coordinator.noteSleep(now: start.addingTimeInterval(3600), uptime: 4600)
        coordinator.noteSleep(now: start.addingTimeInterval(25200), uptime: 8200)
        elapsed = [900101: 7_200_000, 900102: 1_800_000]
        await coordinator.check(now: start.addingTimeInterval(43200), uptime: 8200)
        let keys = state.tabs.map { TabArchiveActivity.key(profileId: state.profileId, spaceId: state.spaceId, url: $0.url!) }
        let saved = try await store.tabArchiveActivity(keys: Set(keys))
        XCTAssertEqual(saved[keys[0]], start)
        XCTAssertEqual(saved[keys[1]], start.addingTimeInterval(23400))
        elapsed = [900101: 7_260_000, 900102: 10_000]
        await coordinator.check(now: start.addingTimeInterval(43260), uptime: 8260)
        let updated = try await store.tabArchiveActivity(keys: Set(keys))
        XCTAssertEqual(updated[keys[0]], start)
        XCTAssertEqual(updated[keys[1]], start.addingTimeInterval(43250))
        XCTAssertTrue(coordinator.closingArchiveIds.isEmpty)
    }

    func testIdleKioskArchivesAsKioskEntryInItsPreferredSpace() async throws {
        let (store, spaceIds) = try await coreStore(spaces: ["first", "kiosk-home"])
        let kioskHome = try XCTUnwrap(spaceIds["kiosk-home"])
        let kiosk = kioskState(in: store)
        kiosk.preferredSpaceId = kioskHome
        // The re-check after the draft is saved uses the real clock.
        let start = Date().addingTimeInterval(-7200)
        let preference = KioskArchivePreference(interval: .oneHour, enabledAt: start.addingTimeInterval(-60))
        var closed = false
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
            closed = true
            kiosk.tabs.removeAll { $0 === tab }
        }, closeTimeout: 0.5, statesProvider: { [kiosk] }, elapsedProvider: { _ in [:] },
           kioskPreferenceProvider: { preference })
        await coordinator.check(now: start)
        await coordinator.check(now: start.addingTimeInterval(3599))
        XCTAssertFalse(closed, "The first observation starts a Kiosk's idle time")
        await coordinator.check(now: start.addingTimeInterval(3600))
        try await settle(coordinator)
        XCTAssertTrue(closed)
        let records = try await store.tabArchives()
        let record = try XCTUnwrap(records.first?.record)
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(record.fromKiosk)
        XCTAssertEqual(record.reason, .autoArchived)
        XCTAssertEqual(record.sourceSpaceId, kioskHome)
        XCTAssertEqual(record.lastActiveAt, start)
        XCTAssertEqual(record.members.map(\.url), ["https://kiosk.example/"])
    }

    func testKioskStaysOpenWhenKioskArchiveIsOffOrIncognito() async throws {
        let (store, _) = try await coreStore(spaces: ["kiosk-home"])
        let start = Date().addingTimeInterval(-7200)
        let cases = [(KioskArchivePreference(), false),
                     (KioskArchivePreference(interval: .oneHour, enabledAt: start), true)]
        for (preference, isIncognito) in cases {
            let kiosk = kioskState(in: store, isIncognito: isIncognito)
            let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Kiosk closed") },
                statesProvider: { [kiosk] }, elapsedProvider: { _ in [:] }, kioskPreferenceProvider: { preference })
            await coordinator.check(now: start)
            await coordinator.check(now: start.addingTimeInterval(7200))
            XCTAssertTrue(coordinator.closingArchiveIds.isEmpty)
        }
        let rows = try await store.tabArchives()
        XCTAssertTrue(rows.isEmpty)
    }

    func testKioskArchiveStartsWhenTurnedOnAndClearsWhenOff() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TabArchiveTests-\(UUID().uuidString)"))
        let start = Date(timeIntervalSince1970: 1000)
        PhiPreferences.GeneralSettings.saveKioskAutoArchiveInterval(.sixHours, now: start, to: defaults)
        PhiPreferences.GeneralSettings.saveKioskAutoArchiveInterval(.oneHour, now: start.addingTimeInterval(60), to: defaults)
        XCTAssertEqual(PhiPreferences.GeneralSettings.loadKioskArchivePreference(from: defaults),
                       KioskArchivePreference(interval: .oneHour, enabledAt: start))
        PhiPreferences.GeneralSettings.saveKioskAutoArchiveInterval(.off, to: defaults)
        XCTAssertEqual(PhiPreferences.GeneralSettings.loadKioskArchivePreference(from: defaults), KioskArchivePreference())
        #if DEBUG || NIGHTLY_BUILD
        PhiPreferences.GeneralSettings.saveKioskAutoArchiveInterval(.fifteenSeconds, now: start, to: defaults)
        let preference = PhiPreferences.GeneralSettings.loadKioskArchivePreference(from: defaults)
        XCTAssertEqual(preference.interval, .fifteenSeconds)
        XCTAssertEqual(preference.interval.checkInterval, 15)
        XCTAssertFalse(preference.isDue(lastUsedAt: start, now: start.addingTimeInterval(14.99)))
        XCTAssertTrue(preference.isDue(lastUsedAt: start, now: start.addingTimeInterval(15)))
        #endif
    }

    func testSeparateAccountStoresDoNotShareArchives() async throws {
        let first = try store()
        let second = try store()
        try await first.saveTabArchive(record(), pending: false)
        let rows = try await second.tabArchives()
        XCTAssertTrue(rows.isEmpty)
    }

    func testClosedStoreRejectsArchiveWrites() async throws {
        let store = try store()
        try await store.closeForAccountDirectoryRemoval()
        do {
            try await store.saveTabArchive(record(), pending: true)
            XCTFail("A closed store must not authorize a close")
        } catch { }
    }

    func testV13StoreMigratesWithExistingProfilesAndSpaces() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let url = directory.appendingPathComponent("migration.sqlite")
        do {
            let old = try ModelContainer(for: Schema(versionedSchema: TabDataModelSchemaV13.self), configurations: ModelConfiguration(url: url))
            old.mainContext.insert(TabDataModelSchemaV13.ProfileModel(profileId: "work", displayName: "Work"))
            old.mainContext.insert(TabDataModelSchemaV13.SpaceModel(spaceId: "research", profileId: "work", name: "Research", colorHex: "#123456", iconName: "circle", sortOrder: 0))
            try old.mainContext.save()
        }
        let upgraded = try ModelContainer(for: Schema(versionedSchema: TabDataModelSchemaV15.self), migrationPlan: TabDataModelMigrationPlan.self, configurations: ModelConfiguration(url: url))
        XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<ProfileModel>()).first?.displayName, "Work")
        XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<SpaceModel>()).first?.spaceId, "research")
        XCTAssertTrue(try upgraded.mainContext.fetch(FetchDescriptor<TabArchiveModel>()).isEmpty)
        XCTAssertTrue(try upgraded.mainContext.fetch(FetchDescriptor<TabArchivePreferenceModel>()).isEmpty)
    }

    private func state(in store: LocalStore, split: Bool = false) -> BrowserState {
        let state = BrowserState(windowId: 900001, localStore: store, profileId: "Default", spaceId: "space-a")
        state.tabs = [Tab(guid: 900101, url: "https://a.example/", isActive: false, index: 0)]
        if split {
            state.tabs.append(Tab(guid: 900102, url: "https://b.example/", isActive: false, index: 1))
            state.splits = [SplitGroup(id: "test-split", tabIds: [900101, 900102], layout: .horizontal, fractions: [0.35, 0.65])]
        }
        state.updateNormalTabs()
        return state
    }

    private func kioskState(in store: LocalStore, isIncognito: Bool = false) -> KioskBrowserState {
        let kiosk = KioskBrowserState(windowId: 900501, localStore: store, profileId: "Default", isIncognito: isIncognito)
        kiosk.tabs = [Tab(guid: 900601, url: "https://kiosk.example/", isActive: true, index: 0)]
        return kiosk
    }

    private func settle(_ coordinator: TabArchiveCoordinator) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !coordinator.closingArchiveIds.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(coordinator.closingArchiveIds.isEmpty)
    }

    func testArchivingEitherSplitPanePersistsOneRecordBeforeClosingBoth() async throws {
        for selectedIndex in [0, 1] {
            let store = try store()
            let state = state(in: store, split: true)
            var closed: [Int] = []
            let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
                let rows = try? store.getMainContext()?.fetch(FetchDescriptor<TabArchiveModel>())
                XCTAssertEqual(rows?.count, 1, "The recovery record must be durable before any close")
                XCTAssertEqual(rows?.first?.isPending, true)
                closed.append(tab.guid)
                state.tabs.removeAll { $0 === tab }
            }, closeTimeout: 0.1)
            let target = state.tabs[selectedIndex]
            XCTAssertTrue(coordinator.archive(target, in: state, reason: .manuallyArchived))
            // A second request for the same unit must not start another archive.
            XCTAssertFalse(coordinator.archive(state.tabs[1 - selectedIndex], in: state, reason: .manuallyArchived))
            try await settle(coordinator)
            let entries = try await store.tabArchives()
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.record.members.map(\.url), ["https://a.example/", "https://b.example/"])
            XCTAssertEqual(Set(closed), [900101, 900102])
            XCTAssertEqual(entries.first?.record.reason, .manuallyArchived)
            XCTAssertEqual(entries.first?.record.splitLayout, "horizontal")
            XCTAssertEqual(entries.first?.record.splitRatio, 0.35)
        }
    }

    func testSchedulerArchivesIdleThreeAndFourPaneSplitsTogether() async throws {
        for fractions in [[0.2, 0.3, 0.5], [0.1, 0.2, 0.3, 0.4]] {
            let store = try store()
            let state = state(in: store)
            let panes = fractions.indices.map { slot in
                Tab(guid: 900101 + slot, url: "https://pane.example/\(slot)", isActive: false, index: slot)
            }
            state.tabs = panes
            let group = SplitGroup(id: "wide", tabIds: panes.map(\.guid), layout: .vertical, fractions: fractions)
            state.splits = [group]
            state.updateNormalTabs()
            let now = Date()
            let previous = now.addingTimeInterval(-86400)
            try await store.setTabArchivePreference(profileId: state.profileId, interval: .twelveHours, now: previous)
            let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
                state.tabs.removeAll { $0 === tab }
            }, statesProvider: { [state] }, elapsedProvider: { _ in
                Dictionary(uniqueKeysWithValues: panes.map { ($0.guid, 172_800_000) })
            })

            await coordinator.check(now: previous)
            panes.last?.setActive(true)
            await coordinator.check(now: previous.addingTimeInterval(3600))
            XCTAssertEqual(state.tabs.count, panes.count)
            panes.last?.setActive(false)
            await coordinator.check(now: previous.addingTimeInterval(43200))
            XCTAssertTrue(coordinator.closingArchiveIds.isEmpty, "The most recently used pane protects the group")
            await coordinator.check(now: now)
            try await settle(coordinator)
            XCTAssertTrue(state.tabs.isEmpty)
            let records = try await store.tabArchives()
            XCTAssertEqual(records.count, 1)
            let record = try XCTUnwrap(records.first?.record)
            XCTAssertEqual(record.members.map(\.url), panes.compactMap(\.url))
            XCTAssertEqual(record.splitLayout, group.layout.rawValue)
            XCTAssertEqual(record.paneFractions, group.fractions)
            XCTAssertEqual(record.lastActiveAt, previous.addingTimeInterval(3600))
        }
    }

    func testIdleLocalPagesCloseWithoutEntryAndSplitPartnerArchivesAlone() async throws {
        let store = try store()
        let state = state(in: store)
        state.tabs = [Tab(guid: 900101, url: "https://a.example/", isActive: false, index: 0),
                      Tab(guid: 900102, url: "chrome://newtab/", isActive: false, index: 1),
                      Tab(guid: 900103, url: "about:blank", isActive: false, index: 2)]
        state.splits = [SplitGroup(id: "pair", tabIds: [900101, 900102], layout: .horizontal, fractions: [0.35, 0.65])]
        state.updateNormalTabs()
        let now = Date()
        let previous = now.addingTimeInterval(-86400)
        try await store.setTabArchivePreference(profileId: state.profileId, interval: .twelveHours, now: previous)
        var closed: [Int] = []
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
            closed.append(tab.guid)
            state.tabs.removeAll { $0 === tab }
            state.splits.removeAll { $0.tabIds.contains(tab.guid) }
        }, closeTimeout: 0.1, statesProvider: { [state] }, elapsedProvider: { _ in
            [900101: 172_800_000, 900102: 172_800_000, 900103: 172_800_000]
        })
        XCTAssertFalse(coordinator.archive(state.tabs[2], in: state, reason: .manuallyArchived))

        await coordinator.check(now: previous)
        await coordinator.check(now: now)
        XCTAssertEqual(Set(closed), [900102, 900103])
        let drafts = try await store.tabArchives(includePending: true)
        XCTAssertTrue(drafts.isEmpty)

        await coordinator.check(now: now)
        try await settle(coordinator)
        XCTAssertTrue(state.tabs.isEmpty)
        let records = try await store.tabArchives()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.record.members.map(\.url), ["https://a.example/"])
        XCTAssertNil(records.first?.record.splitLayout)
    }

    func testMissingPanePreventsArchivingPartialSplit() async throws {
        let store = try store()
        let state = state(in: store, split: true)
        state.splits = [SplitGroup(id: "incomplete", tabIds: [900101, 900102, 900103],
                                   layout: .horizontal, fractions: [])]
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Partial close") })
        XCTAssertFalse(coordinator.archive(state.tabs[0], in: state, reason: .manuallyArchived))
    }

    func testAutomaticCloseProtectsWholeSplitWhenOnePaneIsActive() async throws {
        let store = try store()
        let state = state(in: store, split: true)
        state.tabs[1].setActive(true)
        var closed = false
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in closed = true })
        XCTAssertFalse(coordinator.archive(state.tabs[0], in: state))
        try await settle(coordinator)
        let records = try await store.tabArchives(includePending: true)
        XCTAssertFalse(closed)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(state.tabs.count, 2)
    }

    func testAutomaticCloseProtectsGeneratingChatOnEitherSplitPane() async throws {
        let store = try store()
        let state = state(in: store, split: true)
        state.tabs[1].isPairedChatGenerating = true
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Protected split closed") })
        XCTAssertFalse(coordinator.archive(state.tabs[0], in: state))
        try await settle(coordinator)
        let records = try await store.tabArchives(includePending: true)
        XCTAssertTrue(records.isEmpty)
    }

    func testRefusedCloseRemovesDraftAndPreservesOriginalTab() async throws {
        let store = try store()
        let state = state(in: store)
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in }, closeTimeout: 0.1)
        XCTAssertTrue(coordinator.archive(state.tabs[0], in: state, reason: .manuallyArchived))
        try await settle(coordinator)
        let records = try await store.tabArchives(includePending: true)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(state.tabs.count, 1)
    }

    func testAccountSwitchDuringSavePreventsClose() async throws {
        let store = try store()
        let state = state(in: store)
        var current: LocalStore? = store
        let coordinator = TabArchiveCoordinator(storeProvider: { current }, closeTab: { _ in XCTFail("Retired account tab closed") })
        XCTAssertTrue(coordinator.archive(state.tabs[0], in: state, reason: .manuallyArchived))
        current = nil
        try await settle(coordinator)
        let records = try await store.tabArchives(includePending: true)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(state.tabs.count, 1)
    }

    func testAIChatAndPinnedTabsAreExcludedEvenWithOrdinaryURLs() async throws {
        let store = try store()
        let state = state(in: store)
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Auxiliary or saved tab closed") })
        let tab = state.tabs[0]
        tab.isPinned = true
        XCTAssertFalse(coordinator.archive(tab, in: state, reason: .manuallyArchived))
        tab.isPinned = false
        // Use the actual AI marker rather than relying only on URL exclusion.
        tab.guidInLocalDB = BrowserState.aiChatId(for: "page")
        XCTAssertFalse(coordinator.archive(tab, in: state, reason: .manuallyArchived))
    }


    #if DEBUG || NIGHTLY_BUILD
    func testAutoArchiveToastCountsCommittedTabsAndOpensArchivedHistory() async throws {
        let store = try store()
        let state = ArchiveToastBrowserState(windowId: 901000, localStore: store, profileId: "Default", spaceId: "space-a")
        state.tabs = (1...4).map { Tab(guid: $0, url: "https://example.test/\($0)", isActive: false, index: $0 - 1) }
        state.splits = [SplitGroup(id: "pair", tabIds: [1, 2], layout: .horizontal, fractions: [])]
        state.updateNormalTabs()
        let center = OverlayToastCenter.shared
        defer { center.clearWindow(windowId: state.windowId) }
        let now = Date()
        try await store.setTabArchivePreference(profileId: state.profileId, interval: .oneMinute, now: now.addingTimeInterval(-300))
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
            if tab.guid != 4 { state.tabs.removeAll { $0 === tab } }
        }, closeTimeout: 0.1, statesProvider: { [state] }, elapsedProvider: { _ in
            [1: 300_000, 2: 300_000, 3: 300_000, 4: 300_000]
        })
        let shown = expectation(description: "One toast after all closes settle")
        var toasts: [OverlayToastItem] = []
        let observation = center.visibleToastsPublisher(for: state.windowId).sink { items in
            if let item = items.first { toasts.append(item); shown.fulfill() }
        }
        defer { observation.cancel() }
        await coordinator.check(now: now.addingTimeInterval(-120))
        XCTAssertTrue(toasts.isEmpty)
        await coordinator.check(now: now)
        await fulfillment(of: [shown], timeout: 3)
        XCTAssertEqual(toasts.count, 1)
        let toast = try XCTUnwrap(toasts.first)
        XCTAssertEqual(toast.title, "3 tabs auto archived.")
        XCTAssertEqual(toast.placement, .topTrailing)
        XCTAssertEqual(state.tabs.map(\.guid), [4])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 70),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let toastView = NSHostingView(rootView: OverlayToastView(toast: toast))
        window.contentView = toastView
        toastView.layoutSubtreeIfNeeded()
        func actionButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityIdentifier() == "overlayToast.action",
               !button.isHiddenOrHasHiddenAncestor { return button }
            return view.subviews.lazy.compactMap { actionButton(in: $0) }.first
        }
        let button = try XCTUnwrap(actionButton(in: toastView))
        XCTAssertEqual(button.title, "View Archive")
        button.performClick(nil)
        XCTAssertEqual(NativeTabPage(url: state.openedURL), .history(.archives))
        XCTAssertEqual(NativeTabPage(url: "chrome://history/"), .history(.visits))
    }

    func testSchedulerArchivesIdleSplitAsOneUnitAfterThreshold() async throws {
        let store = try store()
        let state = state(in: store, split: true)
        let now = Date()
        try await store.setTabArchivePreference(profileId: "Default", interval: .oneMinute, now: now.addingTimeInterval(-300))
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { tab in
            state.tabs.removeAll { $0 === tab }
        }, closeTimeout: 0.1, statesProvider: { [state] }, elapsedProvider: { _ in [900101: 180_000, 900102: 180_000] })
        await coordinator.check(now: now.addingTimeInterval(-120))
        XCTAssertEqual(state.tabs.count, 2, "First observation starts a grace period")
        await coordinator.check(now: now)
        try await settle(coordinator)
        let rows = try await store.tabArchives()
        XCTAssertTrue(state.tabs.isEmpty)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.record.reason, .autoArchived)
        XCTAssertEqual(rows.first?.record.members.count, 2)
    }

    func testSchedulerUsesMostRecentSplitPaneActivity() async throws {
        let store = try store()
        let state = state(in: store, split: true)
        let now = Date()
        try await store.setTabArchivePreference(profileId: "Default", interval: .oneMinute, now: now.addingTimeInterval(-300))
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Recent split closed") },
            statesProvider: { [state] }, elapsedProvider: { _ in [900101: 180_000, 900102: 10_000] })
        await coordinator.check(now: now.addingTimeInterval(-120))
        await coordinator.check(now: now)
        try await settle(coordinator)
        let rows = try await store.tabArchives(includePending: true)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(state.tabs.count, 2)
    }

    func testActiveDuplicateURLProtectsEarlierCandidateInSameScan() async throws {
        let store = try store()
        let state = state(in: store)
        let active = Tab(guid: 900102, url: "https://a.example/", isActive: true, index: 1)
        state.tabs.append(active)
        state.updateNormalTabs()
        let now = Date()
        try await store.setTabArchivePreference(profileId: "Default", interval: .oneMinute, now: now.addingTimeInterval(-300))
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Active URL bucket closed") },
            statesProvider: { [state] }, elapsedProvider: { _ in [900101: 180_000, 900102: 180_000] })
        await coordinator.check(now: now.addingTimeInterval(-120))
        await coordinator.check(now: now)
        try await settle(coordinator)
        let rows = try await store.tabArchives(includePending: true)
        XCTAssertTrue(rows.isEmpty)
    }

    func testSchedulerLeavesDisabledProfileAndUnknownActivityUntouched() async throws {
        let store = try store()
        let state = state(in: store)
        let now = Date()
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Unproven idle tab closed") },
            statesProvider: { [state] }, elapsedProvider: { _ in [:] })
        await coordinator.check(now: now.addingTimeInterval(-120))
        try await store.setTabArchivePreference(profileId: "Default", interval: .oneMinute, now: now.addingTimeInterval(-300))
        await coordinator.check(now: now)
        try await settle(coordinator)
        let rows = try await store.tabArchives(includePending: true)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(state.tabs.count, 1)
    }

    #endif

    func testStoppingSchedulerBeforeQueuedClosePreventsTabRemoval() async throws {
        let store = try store()
        let state = state(in: store)
        let coordinator = TabArchiveCoordinator(storeProvider: { store }, closeTab: { _ in XCTFail("Tab closed during quit") })
        XCTAssertTrue(coordinator.archive(state.tabs[0], in: state, reason: .manuallyArchived))
        coordinator.stop()
        try await settle(coordinator)
        let rows = try await store.tabArchives(includePending: true)
        XCTAssertTrue(rows.isEmpty)
    }
}

private final class ArchiveToastBrowserState: BrowserState {
    private(set) var openedURL: String?

    override func createTab(_ url: String?, customGuid: String? = nil, focusAfterCreate: Bool = true,
                            fromPinOrBookmark: Bool = false) {
        openedURL = url
    }
}
