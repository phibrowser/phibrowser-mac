// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import XCTest
@testable import Phi

/// The content surface (chromium ADR 0014) is sent once per Space instance,
/// right after its window. When the Mac rebuilds the controller of a Space
/// instance, for a dangling window materialized after login or a window
/// rebound to another account, the new controller has to carry the surface
/// over, or the instance draws without one for the rest of its life.
///
/// The bridge push is faked by calling the coordinator's delegate method.
/// Chromium knows no Browser under these window ids, so the bridge calls
/// made along the way return early (as in `ClosedWindowReleaseTests`).
@MainActor
final class ContentSurfaceControllerRebuildTests: XCTestCase {
    private var store: LocalStore!
    private var directory: URL!
    private var accountDirectory: URL!
    private var otherStore: LocalStore?
    private var otherAccountDirectory: URL?
    private var previousLayout: Any?
    private let manager = SpaceManager(observeAccountChanges: false)
    private var chromiumWindows: [NSWindow] = []
    private var subscriptions = Set<AnyCancellable>()
    /// Dangling records this test added to the process-wide registry; a
    /// record processed one at a time is not removed by the registry.
    private var danglingWindowIds: [Int] = []
    // Counted across tests: the registry is the process-wide singleton, so
    // an id must not repeat within the host process.
    private static var nextWindowId = 123459101

    override func setUp() async throws {
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let account = Account(userID: "surface-rebuild-test-\(UUID().uuidString)")
        accountDirectory = account.userDataStorage
        store = LocalStore(account: account, storeDirectoryURL: directory, presentsCompatibilityAlerts: false)
        account.localStorage = store
    }

    override func tearDown() async throws {
        subscriptions.removeAll()
        manager.discardSpacePrewarm()
        BrowserWindowControllersManager.shared.removeDanglingWindowsForTesting(ids: danglingWindowIds)
        danglingWindowIds.removeAll()
        for slot in manager.slots { slot.closeShellIfPresent() }
        chromiumWindows.forEach { $0.close() }
        chromiumWindows.removeAll()
        // Drain queued UI reads before resetting their SwiftData context.
        let drained = expectation(description: "UI updates drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try await otherStore?.closeForAccountDirectoryRemoval()
        otherStore = nil
        for url in [directory, accountDirectory, otherAccountDirectory].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        try await super.tearDown()
    }

    func testMaterializedDanglingWindowAdoptsItsSurfaceBeforeReplayingPendingTabs() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let windowId = Self.takeWindowId()
        let chromiumWindow = makeChromiumWindow(for: slot)
        registry.addDanglingWindow(chromiumWindow, windowId: windowId, browserType: .normal,
                                   profileId: "Default", spaceId: "first", slot: slot)
        danglingWindowIds.append(windowId)
        registry.addPendingTabToDanglingWindow(
            Tab(url: "https://example.com", isActive: true, index: 0), windowId: windowId)
        let hostingView = NSView()
        // Chromium sends the surface right after the window, before login.
        PhiChromiumCoordinator.shared.contentSurfaceCreated(Int64(windowId), hostingView: hostingView)
        let record = try XCTUnwrap(registry.danglingWindows.first { $0.windowId == windowId })
        XCTAssertTrue(record.contentSurfaceView === hostingView,
                      "A dangling window keeps the surface sent for it")

        // Login. The new Space instance must hold the surface before its first
        // replayed tab lands, so that tab mounts into a hosting container.
        var events: [String] = []
        var observations = Set<AnyCancellable>()
        NotificationCenter.default.publisher(for: .mainBrowserWindowCreated)
            .sink { _ in
                guard let state = registry.controller(for: windowId)?.browserState else { return }
                state.$contentSurfaceView.compactMap { $0 }.first()
                    .sink { _ in events.append("surface") }
                    .store(in: &observations)
                state.$tabs.filter { !$0.isEmpty }.first()
                    .sink { _ in events.append("tab") }
                    .store(in: &observations)
            }
            .store(in: &subscriptions)
        registry.processDanglingWindowForTesting(record, account: store.account, mappings: nil)

        let instance = try XCTUnwrap(registry.controller(for: windowId) as? SpaceSessionWindowController)
        XCTAssertTrue(instance.browserState.contentSurfaceView === hostingView)
        XCTAssertEqual(events, ["surface", "tab"])
        let container = instance.mainSplitViewController.webContentContainerViewController
        XCTAssertTrue(hostingView.isDescendant(of: container.view))
        XCTAssertTrue(container.hasContentSurface)
    }

    /// Signing in from Guest gives the migrated bookmarks and pins new
    /// identifiers; an open tab bound to one follows it, in Chromium too.
    func testMaterializedDanglingWindowRebindsItsTabsToTheMigratedRecords() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let windowId = Self.takeWindowId()
        registry.addDanglingWindow(makeChromiumWindow(for: slot), windowId: windowId, browserType: .normal,
                                   profileId: "Default", spaceId: "first", slot: slot)
        danglingWindowIds.append(windowId)
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: "https://example.com", title: nil)
        let tab = Tab(url: "https://example.com", isActive: true, index: 0,
                      webContentView: wrapper, customGuid: "guest-bookmark")
        registry.addPendingTabToDanglingWindow(tab, windowId: windowId)
        let record = try XCTUnwrap(registry.danglingWindows.first { $0.windowId == windowId })
        registry.processDanglingWindowForTesting(
            record, account: store.account,
            mappings: DataCoreGuestMappings(bookmarkIDs: ["guest-bookmark": "account-bookmark"]))

        XCTAssertEqual(tab.guidInLocalDB, "account-bookmark")
        XCTAssertEqual(wrapper.customValues.last, "account-bookmark")
    }

    /// The page of a Pin that did not move is in no pinned list, so it has to
    /// be in the tab list.
    func testReboundWindowMakesThePageOfAMissingPinAnOrdinaryTab() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let windowId = Self.takeWindowId()
        let old = makeSpaceInstance(in: slot, spaceId: "first", windowId: windowId)
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: "https://example.com", title: nil)
        let tab = Tab(url: "https://example.com", isActive: true, index: 0,
                      webContentView: wrapper, customGuid: "guest-pin")
        old.browserState.handleNewTabFromChromium(tab)
        tab.isPinned = true
        old.browserState.updateNormalTabs()
        XCTAssertFalse(old.browserState.normalTabs.contains { $0 === tab })

        registry.rebindWindowControllerForTesting(old, to: makeOtherAccount(), mappings: .empty)

        let replacement = try XCTUnwrap(registry.controller(for: windowId) as? SpaceSessionWindowController)
        XCTAssertFalse(tab.isPinned)
        XCTAssertNil(tab.guidInLocalDB)
        XCTAssertEqual(wrapper.customValues.last, "")
        XCTAssertTrue(replacement.browserState.normalTabs.contains { $0 === tab })
    }

    /// The default Space can be mapped to another ID, and a split opened from
    /// a bookmark follows the bookmark.
    func testReboundWindowFollowsTheDefaultSpaceAndTheBookmarkOfItsSplit() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let windowId = Self.takeWindowId()
        let old = makeSpaceInstance(in: slot, spaceId: LocalStore.defaultSpaceId, windowId: windowId)
        let tabs = (0..<2).map { Tab(url: "https://example.com/\($0)", isActive: $0 == 0, index: $0) }
        for (index, tab) in tabs.enumerated() {
            tab.guid = windowId * 10 + index
            old.browserState.handleNewTabFromChromium(tab)
        }
        old.browserState.handleSplitCreated(splitId: "split", tabIds: tabs.map(\.guid),
                                            layout: .vertical, fractions: [0.5, 0.5])
        old.browserState.splitBookmarkBindings["guest-bookmark"] = "split"

        registry.rebindWindowControllerForTesting(
            old, to: makeOtherAccount(),
            mappings: DataCoreGuestMappings(spaceIDs: [LocalStore.defaultSpaceId: "moved-default"],
                                            bookmarkIDs: ["guest-bookmark": "account-bookmark"]))

        let replacement = try XCTUnwrap(registry.controller(for: windowId) as? SpaceSessionWindowController)
        XCTAssertEqual(replacement.spaceId, "moved-default")
        XCTAssertTrue(slot.windowsBySpaceId["moved-default"] === replacement)
        XCTAssertNil(slot.windowsBySpaceId[LocalStore.defaultSpaceId])
        XCTAssertEqual(replacement.browserState.splitBookmarkBindings, ["account-bookmark": "split"])
    }

    /// A split reopened from its Pins: the pages do not say that they are
    /// pinned, the records do.
    func testReboundWindowMakesASplitOfMissingPinsAnOrdinaryOne() throws {
        let registry = BrowserWindowControllersManager.shared
        let windowId = Self.takeWindowId()
        let old = makeSpaceInstance(in: makeSlot(), spaceId: "first", windowId: windowId)
        let tabs = makePinnedSplit(in: old, windowId: windowId)
        XCTAssertFalse(tabs.contains { $0.isPinned })
        XCTAssertEqual(old.browserState.splits.map(\.isPinned), [true])

        registry.rebindWindowControllerForTesting(old, to: makeOtherAccount(), mappings: .empty)

        let state = try XCTUnwrap(registry.controller(for: windowId)).browserState
        XCTAssertEqual(state.splits.map(\.isPinned), [false])
        XCTAssertEqual(tabs.map(\.guidInLocalDB), [nil, nil])
        XCTAssertEqual(Set(state.normalTabs.map(\.guid)), Set(tabs.map(\.guid)))
    }

    /// The transfer goes on after the sign-in: until it lands the pages are
    /// ordinary ones, and then they follow the rows that they came from.
    func testTiesOfAnOwedTransferAreKeptUntilItLands() throws {
        let registry = BrowserWindowControllersManager.shared
        let windowId = Self.takeWindowId()
        let old = makeSpaceInstance(in: makeSlot(), spaceId: "first", windowId: windowId)
        let tabs = makePinnedSplit(in: old, windowId: windowId)
        let panes = (4..<6).map { Tab(url: "https://example.com/\($0)", isActive: false, index: $0) }
        for (index, pane) in panes.enumerated() {
            pane.guid = windowId * 10 + 4 + index
            old.browserState.handleNewTabFromChromium(pane)
        }
        old.browserState.handleSplitCreated(splitId: "from-bookmark", tabIds: panes.map(\.guid),
                                            layout: .vertical, fractions: [0.5, 0.5])
        old.browserState.splitBookmarkBindings["guest-bookmark"] = "from-bookmark"
        let account = makeOtherAccount()

        registry.rebindWindowControllerForTesting(old, to: account, mappings: .empty, ties: .keep)

        let owed = try XCTUnwrap(registry.controller(for: windowId))
        XCTAssertEqual(owed.browserState.splits.map(\.isPinned), [false, false])
        XCTAssertEqual(owed.browserState.splitBookmarkBindings, [:])
        XCTAssertEqual(Set(owed.browserState.normalTabs.map(\.guid)), Set((tabs + panes).map(\.guid)))
        XCTAssertEqual(tabs.map(\.guidInLocalDB), ["guest-pin-0", "guest-pin-1"])
        let ties = GuestPageTies.of(account)
        XCTAssertEqual(ties, GuestPageTies(rows: ["guest-pin-0", "guest-pin-1"],
                                           splits: ["from-bookmark": "guest-bookmark"], spaces: ["first"]))

        func pin(_ index: Int) -> DataCoreGuestMappings.Pin {
            .init(id: "account-pin-\(index)", owner: .app, panes: ["account-pin-0", "account-pin-1"])
        }
        registry.rebindWindowControllerForTesting(
            owed, to: account,
            mappings: DataCoreGuestMappings(bookmarkIDs: ["guest-bookmark": "account-bookmark"],
                                            pins: ["guest-pin-0": [pin(0)], "guest-pin-1": [pin(1)]]),
            ties: .land(ties))

        let landed = try XCTUnwrap(registry.controller(for: windowId)).browserState
        XCTAssertEqual(tabs.map(\.guidInLocalDB), ["account-pin-0", "account-pin-1"])
        XCTAssertEqual(landed.splitBookmarkBindings, ["account-bookmark": "from-bookmark"])
    }

    /// The user opened the arrived Space before the guest's window followed
    /// its Space: neither window closes.
    func testAWindowWhoseSpaceIsOpenAlreadyGetsAGroupOfItsOwn() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let guestId = Self.takeWindowId()
        let openedId = Self.takeWindowId()
        let guest = makeSpaceInstance(in: slot, spaceId: "guest-space", windowId: guestId)
        let opened = makeSpaceInstance(in: slot, spaceId: "arrived-space", windowId: openedId)

        registry.rebindWindowControllerForTesting(
            guest, to: makeOtherAccount(),
            mappings: DataCoreGuestMappings(spaceIDs: ["guest-space": "arrived-space"]), ties: .land(GuestPageTies()))

        let replacement = try XCTUnwrap(registry.controller(for: guestId) as? SpaceSessionWindowController)
        XCTAssertEqual(replacement.spaceId, "arrived-space")
        XCTAssertTrue(slot.windowsBySpaceId["arrived-space"] === opened)
        XCTAssertNil(slot.windowsBySpaceId["guest-space"])
        let separate = try XCTUnwrap(replacement.slot)
        XCTAssertFalse(separate === slot)
        XCTAssertTrue(separate.windowsBySpaceId["arrived-space"] === replacement)
        XCTAssertTrue(registry.controller(for: openedId) === opened)
    }

    func testReboundWindowKeepsItsSurface() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let windowId = Self.takeWindowId()
        let old = makeSpaceInstance(in: slot, spaceId: "first", windowId: windowId)
        present(old, in: slot)
        let hostingView = NSView()
        PhiChromiumCoordinator.shared.contentSurfaceCreated(Int64(windowId), hostingView: hostingView)
        let oldContainer = old.mainSplitViewController.webContentContainerViewController
        XCTAssertTrue(old.browserState.contentSurfaceView === hostingView)
        XCTAssertTrue(hostingView.isDescendant(of: oldContainer.view))

        // A Guest sign-in, or its rollback, rebuilds every Space instance
        // against the destination account. Chromium does not send the
        // surface again.
        registry.rebindWindowControllerForTesting(old, to: makeOtherAccount(), mappings: nil)

        let replacement = try XCTUnwrap(registry.controller(for: windowId) as? SpaceSessionWindowController)
        XCTAssertFalse(replacement === old)
        XCTAssertTrue(replacement.browserState.contentSurfaceView === hostingView)
        let container = replacement.mainSplitViewController.webContentContainerViewController
        XCTAssertTrue(hostingView.isDescendant(of: container.view))
        XCTAssertTrue(container.hasContentSurface)
        XCTAssertFalse(hostingView.isDescendant(of: oldContainer.view))
    }

    func testWindowCreatedWithBrowserAccessAdoptsItsSurfaceDirectly() throws {
        let registry = BrowserWindowControllersManager.shared
        let slot = makeSlot()
        let windowId = Self.takeWindowId()
        let instance = makeSpaceInstance(in: slot, spaceId: "first", windowId: windowId)
        present(instance, in: slot)
        let hostingView = NSView()
        PhiChromiumCoordinator.shared.contentSurfaceCreated(Int64(windowId), hostingView: hostingView)
        XCTAssertTrue(instance.browserState.contentSurfaceView === hostingView)
        XCTAssertFalse(registry.hasDanglingWindow(for: windowId))
        let container = instance.mainSplitViewController.webContentContainerViewController
        XCTAssertTrue(hostingView.isDescendant(of: container.view))
        XCTAssertTrue(container.hasContentSurface)
    }

    private static func takeWindowId() -> Int {
        nextWindowId += 1
        return nextWindowId
    }

    /// A slot in the registry with its shell window.
    private func makeSlot() -> SpaceWindowSlot {
        let slot = manager.createSlot(initialSpaceId: "first")
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        return slot
    }

    /// Stands in for the hidden Chromium window whose close ends a Space
    /// instance; closed in `tearDown`.
    private func makeChromiumWindow(for slot: SpaceWindowSlot) -> NSWindow {
        let window = NSWindow(contentRect: slot.shell!.window.frame, styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        chromiumWindows.append(window)
        return window
    }

    /// A live Space instance in `slot`'s shell, as `mainBrowserWindowCreated`
    /// builds one with browser access.
    private func makeSpaceInstance(in slot: SpaceWindowSlot, spaceId: String,
                                   windowId: Int) -> SpaceSessionWindowController {
        let chromiumWindow = makeChromiumWindow(for: slot)
        let state = BrowserState(windowId: windowId, localStore: store, profileId: "Default", spaceId: spaceId)
        return SpaceSessionWindowController(window: slot.shell!.window, windowId: windowId,
            profileId: state.profileId, spaceId: state.spaceId, account: store.account,
            slot: slot, browserState: state, chromiumWindow: chromiumWindow)
    }

    /// Two pages of a split that was reopened from its Pin records.
    private func makePinnedSplit(in instance: SpaceSessionWindowController, windowId: Int) -> [Tab] {
        let state = instance.browserState
        state.pinnedTabs = (0..<2).map {
            Tab(url: "https://example.com/\($0)", isActive: false, index: $0, customGuid: "guest-pin-\($0)")
        }
        let tabs = (0..<2).map { index in
            let tab = Tab(url: "https://example.com/\(index)", isActive: index == 0, index: index,
                          customGuid: "guest-pin-\(index)")
            tab.guid = windowId * 10 + index
            state.handleNewTabFromChromium(tab)
            return tab
        }
        state.handleSplitCreated(splitId: "pinned", tabIds: tabs.map(\.guid), layout: .vertical, fractions: [0.5, 0.5])
        return tabs
    }

    /// Shows `instance` in `slot`'s shell and lays its tree out there.
    private func present(_ instance: SpaceSessionWindowController, in slot: SpaceWindowSlot) {
        slot.presentRequestedSession(instance, activate: false)
        slot.shell?.split.setSidebarGeometry(width: 240, collapsed: false)
        slot.shell?.split.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(slot.visibleController === instance)
    }

    /// The account a rebind moves the window to, with its own store.
    private func makeOtherAccount() -> Account {
        let account = Account(userID: "surface-rebuild-other-\(UUID().uuidString)")
        let other = LocalStore(account: account,
                               storeDirectoryURL: directory.appendingPathComponent("other-store"),
                               presentsCompatibilityAlerts: false)
        account.localStorage = other
        otherStore = other
        otherAccountDirectory = account.userDataStorage
        return account
    }
}
