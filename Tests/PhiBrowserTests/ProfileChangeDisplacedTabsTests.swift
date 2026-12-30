// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import ObjectiveC
import XCTest
@testable import Phi

/// Answers the window and tab calls a profile change makes, records the tabs it
/// opens, and forwards everything else to the live bridge.
private final class ProfileChangeBridgeStub: NSObject {
    struct OpenedTab: Equatable {
        let url: String
        let windowId: Int
        let focused: Bool
    }

    /// Tabs a respawned window replays (`createNewTab`).
    var replayed: [OpenedTab] = []
    /// Tabs reopened in the materialized window (`createNewTabStrictly`).
    var reopened: [OpenedTab] = []
    var profileIds = ["Default", "Profile 2"]
    /// While true, `ensureProfileLoaded` answers only on `releaseProfileLoads`.
    var holdsProfileLoads = false
    private var heldLoads: [(Bool) -> Void] = []
    var heldLoadCount: Int { heldLoads.count }
    /// Rebuilds the parked window (previous-session id, reserved id).
    var onMaterialize: ((Int, Int) -> PhiGhostMaterializeOutcome)?
    var materializeRequests: [Int] = []
    /// Creates a window for the spawn (reserved id) and returns its id.
    var onCreateBrowser: ((Int) -> Int?)?
    /// Puts a strictly created tab in its window's state.
    var onReopened: ((OpenedTab) -> Void)?
    var forwardingBridge: PhiChromiumBridgeProtocol?

    func releaseProfileLoads() {
        holdsProfileLoads = false
        let loads = heldLoads
        heldLoads.removeAll()
        loads.forEach { $0(true) }
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || forwardingBridge?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { forwardingBridge }

    @objc(listProfiles)
    func listProfiles() -> [[String: Any]] {
        profileIds.map { ["profileId": $0, "displayName": $0, "isLoaded": true, "isInUse": false] }
    }

    @objc(ensureProfileLoaded:completion:)
    func ensureProfileLoaded(_ profileId: String, completion: @escaping (Bool) -> Void) {
        if holdsProfileLoads { heldLoads.append(completion) } else { completion(true) }
    }

    @objc(materializeGhostWindow:profileId:outcomeCompletion:)
    func materializeGhostWindow(_ windowId: Int32, profileId: String,
                                outcomeCompletion: @escaping (PhiGhostMaterializeOutcome) -> Void) {
        materializeRequests.append(Int(windowId))
        outcomeCompletion(onMaterialize?(Int(windowId), 0) ?? .refusedForNow)
    }

    @objc(materializeGhostWindow:profileId:reservedWindowId:outcomeCompletion:)
    func materializeGhostWindow(_ windowId: Int32, profileId: String, reservedWindowId: Int64,
                                outcomeCompletion: @escaping (PhiGhostMaterializeOutcome) -> Void) {
        materializeRequests.append(Int(windowId))
        outcomeCompletion(onMaterialize?(Int(windowId), Int(reservedWindowId)) ?? .refusedForNow)
    }

    @objc(createBrowserWithWindowType:profileId:hidden:reservedWindowId:)
    func createBrowser(windowType: ChromiumBrowserType, profileId: String?, hidden: Bool,
                       reservedWindowId: Int64) -> [String: Any]? {
        onCreateBrowser?(Int(reservedWindowId)).map { ["windowId": NSNumber(value: $0)] }
    }

    @objc(createNewTabWithUrl:windowId:customGuid:focusAfterCreate:)
    func createNewTab(url: String, windowId: Int64, customGuid: String?, focus: Bool) {
        replayed.append(OpenedTab(url: url, windowId: Int(windowId), focused: focus))
    }

    @objc(createNewTabStrictlyWithUrl:windowId:focusAfterCreate:)
    func createNewTabStrictly(url: String, windowId: Int64, focus: Bool) -> Bool {
        let tab = OpenedTab(url: url, windowId: Int(windowId), focused: focus)
        reopened.append(tab)
        onReopened?(tab)
        return true
    }

    @objc(createQuickLookupTabWithWindowId:customGuid:)
    func createQuickLookupTab(windowId: Int64, customGuid: String?) {}
}

/// Changing the Profile of a Space that has a live window and a parked one
/// keeps the tabs of both (PHI-2674). Windows are plain NSWindows standing in
/// for Chromium's: what Chromium records when one closes is not covered here.
/// The Spaces live in the data core (`CoreBackedStore`), which gives each its
/// ID. Dev's cases of a remote rebind are not here: the core hands a Profile
/// change of another device to the app as a snapshot, not as a rebind.
@MainActor
final class ProfileChangeDisplacedTabsTests: XCTestCase {
    private var core: CoreBackedStore!
    private var otherCore: CoreBackedStore?
    private var account: Account { core.account }
    private var manager: SpaceManager!
    private var bridge: ProfileChangeBridgeStub!
    private var originalBridge: PhiChromiumBridgeProtocol?
    private var previousLayout: Any?
    private var previousBoundAccount: Any?
    private var chromiumWindows: [Int: NSWindow] = [:]
    private var nextWindowId = 123459000

    /// The IDs that the core gave the test's Spaces.
    private var space = ""
    private var agentSpace = ""
    private let target = "Profile 2"
    private static let frontWindowId = 101
    private static let parkedWindowId = 102
    private static let secondParkedWindowId = 103

    private let live = ["https://live-1.test/", "https://live-2.test/"]
    private let parked = ["https://parked-1.test/", "https://parked-2.test/"]
    private let secondParked = ["https://parked-3.test/"]

    override func setUp() async throws {
        originalBridge = ChromiumLauncher.sharedInstance().bridge
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        previousBoundAccount = UserDefaults.standard.object(forKey: SpaceManager.lastBoundAccountUserIDKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        core = try await makeCore()
        space = try await core.addSpace(name: "second", colorHex: "#123456", iconName: "circle")
        agentSpace = try await core.addSpace(name: "R1", colorHex: AgentSpaceManager.spaceColorHex,
                                             iconName: AgentSpaceManager.spaceIconName)

        bridge = ProfileChangeBridgeStub()
        bridge.forwardingBridge = originalBridge
        class_addProtocol(ProfileChangeBridgeStub.self,
                          try XCTUnwrap(objc_getProtocol("PhiChromiumBridgeProtocol")))
        ChromiumLauncher.sharedInstance().bridge = try XCTUnwrap(bridge as? PhiChromiumBridgeProtocol)
        XCTAssertTrue(ProfileManager.shared.refresh())
    }

    override func tearDown() async throws {
        ChromiumLauncher.sharedInstance().bridge = originalBridge
        ProfileManager.shared.refresh()
        manager?.discardSpacePrewarm()
        for slot in manager?.slots ?? [] { slot.closeShellIfPresent() }
        chromiumWindows.values.forEach { $0.close() }
        chromiumWindows.removeAll()
        await drain()
        manager = nil
        for store in [core, otherCore].compactMap({ $0 }) {
            await store.close()
            try? FileManager.default.removeItem(at: store.account.userDataStorage)
        }
        core = nil
        otherCore = nil
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        UserDefaults.standard.set(previousBoundAccount, forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    // MARK: - Tabs of the displaced window

    func testLocalChangeReopensTheLiveWindowsTabsThenTheParkedOnes() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        arriveLive(in: slot, urls: live)

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed(live + parked)
        XCTAssertEqual(storedProfileId, target)
        XCTAssertTrue(bridge.reopened.isEmpty)
    }

    /// The refusal is a target Profile that went away during the load:
    /// an import refuses through the same exit but raises a modal alert here.
    func testAChangeRefusedAfterMaterializingReopensTheLiveWindowsTabs() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        arriveLive(in: slot, urls: live)
        bridge.holdsProfileLoads = true
        manager.changeProfile(spaceId: space, toProfileId: target)
        await waitUntil("profile load requested") { self.bridge.heldLoadCount == 1 }

        bridge.profileIds = ["Default"]
        XCTAssertTrue(ProfileManager.shared.refresh())
        bridge.releaseProfileLoads()

        await waitUntil("displaced tabs reopened") { self.bridge.reopened.count == 2 }
        let materialized = try XCTUnwrap(slot.windowController(for: space))
        XCTAssertEqual(bridge.reopened.map(\.url), live)
        XCTAssertEqual(Set(bridge.reopened.map(\.windowId)), [materialized.windowId])
        XCTAssertEqual(storedProfileId, "Default")
    }

    /// The core does not take the rebind: its mount ended during the load.
    func testARebindTheCoreDoesNotTakeReopensTheLiveWindowsTabs() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        arriveLive(in: slot, urls: live)
        bridge.holdsProfileLoads = true
        manager.changeProfile(spaceId: space, toProfileId: target)
        await waitUntil("profile load requested") { self.bridge.heldLoadCount == 1 }

        await account.dataCore.close().value
        bridge.releaseProfileLoads()

        await waitUntil("displaced tabs reopened") { self.bridge.reopened.count == 2 }
        let materialized = try XCTUnwrap(slot.windowController(for: space))
        XCTAssertEqual(bridge.reopened.map(\.url), live)
        XCTAssertEqual(Set(bridge.reopened.map(\.windowId)), [materialized.windowId])
        XCTAssertEqual(publishedProfileId, "Default")
        XCTAssertTrue(bridge.replayed.isEmpty)
    }

    func testATabOpenedWhileTheProfileLoadsIsKept() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        let window = arriveLive(in: slot, urls: live)
        bridge.holdsProfileLoads = true
        manager.changeProfile(spaceId: space, toProfileId: target)
        await waitUntil("profile load requested") { self.bridge.heldLoadCount == 1 }

        let late = "https://late.test/"
        setTabs(live + [late], in: window.browserState)
        bridge.releaseProfileLoads()

        try await assertReplayed(live + [late] + parked)
    }

    func testTwoParkedWindowsAndALiveOneAllKeepTheirTabs() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked,
                                               Self.secondParkedWindowId: secondParked])
        arriveLive(in: slot, urls: live)

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed(live + parked + secondParked)
        XCTAssertEqual(bridge.materializeRequests, [Self.parkedWindowId, Self.secondParkedWindowId])
    }

    func testASecondParkedWindowThatFailsReopensTheLiveWindowsTabs() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked,
                                               Self.secondParkedWindowId: secondParked])
        arriveLive(in: slot, urls: live)
        let rebuild = bridge.onMaterialize
        bridge.onMaterialize = { id, reserved in
            id == Self.secondParkedWindowId ? .refusedForNow : rebuild?(id, reserved) ?? .noSuchGhost
        }

        manager.changeProfile(spaceId: space, toProfileId: target)

        await waitUntil("displaced tabs reopened") { self.bridge.reopened.count == 2 }
        await drain()
        XCTAssertEqual(bridge.reopened.map(\.url), live)
        XCTAssertEqual(slot.windowController(for: space)?.browserState.normalTabs.compactMap(\.url), parked + live)
        XCTAssertEqual(manager.parkedGhostWindowId(forSpaceId: space), Self.secondParkedWindowId)
        XCTAssertEqual(storedProfileId, "Default")
        XCTAssertTrue(bridge.replayed.isEmpty)
    }

    // MARK: - Filter

    func testPinnedNewTabAndEmptyTabsOfTheLiveWindowAreNotReopened() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        let window = arriveLive(in: slot, urls: live)
        let pinned = Tab(guid: 1, url: "https://pinned.test/", isActive: false, index: 0, customGuid: "pin")
        window.browserState.pinnedTabs = [pinned]
        window.browserState.tabs = [
            pinned,
            Tab(guid: 2, url: "chrome://newtab/", isActive: true, index: 1),
            Tab(guid: 3, url: "", isActive: false, index: 2),
        ]
        window.browserState.updateNormalTabs()
        XCTAssertFalse(window.browserState.normalTabs.contains { $0 === pinned })

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed(parked)
    }

    func testTwoTabsOfTheLiveWindowWithOneURLAreBothReopened() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        arriveLive(in: slot, urls: [live[0], live[0]])

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed([live[0], live[0]] + parked)
    }

    // MARK: - Changes that displace nothing

    func testALiveWindowInAnotherSlotIsNotDisplacedOrDoubled() async throws {
        let owner = try await restore(parking: [Self.parkedWindowId: parked])
        let other = manager.createSlot(initialSpaceId: space)
        other.ensureShell(initialFrame: frame)
        arriveLive(in: other, urls: live)
        manager.keySlot = owner

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed(parked + live)
        XCTAssertTrue(bridge.reopened.isEmpty)
    }

    func testARefusedMaterializationKeepsTheLiveWindowAndTheRecord() async throws {
        try await assertFailedMaterializationChangesNothing(.refusedForNow, keepsRecord: true)
    }

    func testAStaleParkedRecordKeepsTheLiveWindow() async throws {
        try await assertFailedMaterializationChangesNothing(.noSuchGhost, keepsRecord: false)
    }

    func testAChangeWithoutAParkedWindowReplaysTheLiveTabsInPlace() async throws {
        let slot = try await restore(parking: [:])
        let old = arriveLive(in: slot, urls: live)

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed(live)
        XCTAssertTrue(bridge.materializeRequests.isEmpty)
        await waitUntil("old window closed") { self.isClosed(old) }
        XCTAssertNotNil(slot.windowController(for: LocalStore.defaultSpaceId))
    }

    /// The Space is on screen nowhere, so its tabs wait for the next
    /// activation.
    func testAChangeWithOnlyAParkedWindowMaterializesItFirst() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])

        manager.changeProfile(spaceId: space, toProfileId: target)

        await waitUntil("profile written") { self.publishedProfileId == self.target }
        XCTAssertEqual(bridge.materializeRequests, [Self.parkedWindowId])
        slot.activate(spaceId: space, animated: false)
        try await assertReplayed(parked)
    }

    /// An import refuses through the same guards but raises a modal alert, so
    /// it is not here.
    func testRefusedChangesMaterializeNothing() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        let window = arriveLive(in: slot, urls: live)

        manager.changeProfile(spaceId: LocalStore.defaultSpaceId, toProfileId: target)
        manager.changeProfile(spaceId: agentSpace, toProfileId: target)
        await drain()
        await drain()

        XCTAssertTrue(bridge.materializeRequests.isEmpty)
        XCTAssertTrue(slot.windowController(for: space) === window)
        XCTAssertFalse(isClosed(window))
        XCTAssertEqual(storedProfileId, "Default")
        XCTAssertTrue(bridge.replayed.isEmpty && bridge.reopened.isEmpty)
    }

    func testActivatingAParkedSpaceOpensNoExtraTab() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])

        slot.activate(spaceId: space, animated: false)

        await waitUntil("parked window rebuilt") { slot.windowController(for: self.space) != nil }
        await drain()
        XCTAssertEqual(slot.windowController(for: space)?.browserState.normalTabs.compactMap(\.url), parked)
        XCTAssertTrue(bridge.replayed.isEmpty && bridge.reopened.isEmpty)
    }

    func testAnAccountSwitchDuringTheLoadReopensNothing() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        arriveLive(in: slot, urls: live)
        bridge.holdsProfileLoads = true
        manager.changeProfile(spaceId: space, toProfileId: target)
        await waitUntil("profile load requested") { self.bridge.heldLoadCount == 1 }

        let next = try await makeCore()
        otherCore = next
        manager.bind(to: next.account)
        bridge.releaseProfileLoads()
        await drain()
        await drain()

        XCTAssertTrue(bridge.replayed.isEmpty && bridge.reopened.isEmpty)
        XCTAssertEqual(next.space(LocalStore.defaultSpaceId)?.profileId, "Default")
    }

    /// Reading the displaced window's tabs must not keep the window alive.
    func testTheDisplacedWindowIsReleasedAfterTheChange() async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        weak var window: SpaceSessionWindowController?
        autoreleasepool { window = arriveLive(in: slot, urls: live) }
        XCTAssertNotNil(window)

        manager.changeProfile(spaceId: space, toProfileId: target)

        try await assertReplayed(live + parked)
        await waitUntil("displaced window released") { window == nil }
    }

    // MARK: - Helpers

    private let frame = NSRect(x: 0, y: 0, width: 1000, height: 700)

    private var storedProfileId: String? {
        core.space(space)?.profileId
    }

    private var publishedProfileId: String? {
        manager.spaces.first { $0.spaceId == space }?.profileId
    }

    /// A new account whose core store knows both Profiles.
    private func makeCore() async throws -> CoreBackedStore {
        try await CoreBackedStore.make(profiles: [("Default", "Default"), (target, target)])
    }

    /// A relaunch that replayed the default Space's window and parked `ghosts`
    /// (window id to tabs) of `space`. The first ghost shares the replayed
    /// window's saved entry, a second one has its own.
    private func restore(parking ghosts: [Int: [String]]) async throws -> SpaceWindowSlot {
        let ids = ghosts.keys.sorted()
        var frontMap = ["\(Self.frontWindowId)": LocalStore.defaultSpaceId]
        if let first = ids.first { frontMap["\(first)"] = space }
        var entries: [[String: Any]] = [[
            "activeSpaceId": LocalStore.defaultSpaceId, "isLandingEntry": true, "windowMap": frontMap,
        ]]
        for id in ids.dropFirst() {
            entries.append(["activeSpaceId": space, "windowMap": ["\(id)": space]])
        }
        XCTAssertTrue(account.userDefaults.set(entries, forKey: .slotsRestoreSnapshot))
        manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: account)
        try await CoreBackedStore.waitUntilShown([space, agentSpace], by: manager)
        await drain()
        let slot = try XCTUnwrap(manager.claimRestoredWindow(
            forRestoredFromWindowId: Self.frontWindowId, profileId: "Default", arrivingWindowId: 201)).slot
        slot.ensureShell(initialFrame: frame)
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId, urls: ["https://front.test/"])
        slot.presentRequestedSession(front, activate: false)
        manager.keySlot = slot
        if !ids.isEmpty {
            manager.applyColdStartParkedGhostReceipt(windowIdsByProfileId: ["Default": ids])
            XCTAssertEqual(manager.parkedGhostWindowId(forSpaceId: space), ids.first)
        }

        // Chromium answers inside the call: the window registers with its tabs.
        bridge.onMaterialize = { [unowned self] id, reserved in
            guard let host = manager.currentSpawn?.slot, let urls = ghosts[id] else { return .noSuchGhost }
            arrive(in: host, spaceId: space, urls: urls, reservedWindowId: reserved)
            return .materialized
        }
        bridge.onCreateBrowser = { [unowned self] reserved in
            guard let host = manager.currentSpawn?.slot else { return nil }
            return arrive(in: host, spaceId: space, profileId: publishedProfileId ?? "",
                          urls: [], reservedWindowId: reserved).windowId
        }
        bridge.onReopened = { [unowned self] tab in
            guard let state = manager.slots.compactMap({ $0.windowController(for: self.space) })
                .first(where: { $0.windowId == tab.windowId })?.browserState else { return }
            setTabs(state.tabs.compactMap(\.url) + [tab.url], in: state)
        }
        return slot
    }

    @discardableResult
    private func arriveLive(in slot: SpaceWindowSlot, urls: [String]) -> SpaceSessionWindowController {
        let window = arrive(in: slot, spaceId: space, urls: urls)
        slot.activate(spaceId: space, animated: false)
        XCTAssertEqual(slot.activeSpaceId, space)
        return window
    }

    /// A Chromium window for `spaceId` arriving in `slot` with `urls` open.
    @discardableResult
    private func arrive(in slot: SpaceWindowSlot, spaceId: String, profileId: String = "Default",
                        urls: [String], reservedWindowId: Int = 0) -> SpaceSessionWindowController {
        let session: SpaceSessionWindowController
        if reservedWindowId > 0, let dormant = slot.dormantSession(forWindowId: reservedWindowId) {
            session = dormant
        } else {
            nextWindowId += 1
            let state = BrowserState(windowId: nextWindowId, localStore: account.localStorage,
                                     profileId: profileId, spaceId: spaceId)
            session = SpaceSessionWindowController(
                window: slot.shell!.window, windowId: nextWindowId, profileId: profileId, spaceId: spaceId,
                account: account, slot: slot, browserState: state, dormant: true)
        }
        setTabs(urls, in: session.browserState)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        chromiumWindows[session.windowId] = window
        session.attachChromiumWindow(window)
        return session
    }

    private func setTabs(_ urls: [String], in state: BrowserState) {
        state.tabs = urls.enumerated().map { index, url in
            Tab(guid: state.windowId * 100 + index, url: url, isActive: index == 0, index: index)
        }
        state.updateNormalTabs()
    }

    /// The respawned window replays exactly `urls`, in order, in one window on
    /// the new Profile, with only the first one focused.
    private func assertReplayed(_ urls: [String], file: StaticString = #filePath,
                                line: UInt = #line) async throws {
        await waitUntil("tabs replayed", file: file, line: line) { !self.bridge.replayed.isEmpty }
        await drain()
        XCTAssertEqual(bridge.replayed.map(\.url), urls, file: file, line: line)
        XCTAssertEqual(bridge.replayed.map(\.focused), urls.indices.map { $0 == 0 }, file: file, line: line)
        XCTAssertEqual(Set(bridge.replayed.map(\.windowId)).count, 1, file: file, line: line)
        XCTAssertEqual(publishedProfileId, target, file: file, line: line)
    }

    /// Nothing changes on the failure, and no list is left behind for a later
    /// change to replay twice.
    private func assertFailedMaterializationChangesNothing(_ outcome: PhiGhostMaterializeOutcome,
                                                           keepsRecord: Bool) async throws {
        let slot = try await restore(parking: [Self.parkedWindowId: parked])
        let window = arriveLive(in: slot, urls: live)
        let rebuild = bridge.onMaterialize
        bridge.onMaterialize = { _, _ in outcome }

        manager.changeProfile(spaceId: space, toProfileId: target)

        await waitUntil("materialization asked for") { self.bridge.materializeRequests.count == 1 }
        await drain()
        XCTAssertTrue(slot.windowController(for: space) === window)
        XCTAssertFalse(isClosed(window))
        XCTAssertEqual(storedProfileId, "Default")
        XCTAssertEqual(manager.parkedGhostWindowId(forSpaceId: space),
                       keepsRecord ? Self.parkedWindowId : nil)
        XCTAssertTrue(bridge.replayed.isEmpty && bridge.reopened.isEmpty)

        guard !keepsRecord else { return }
        bridge.onMaterialize = rebuild
        manager.changeProfile(spaceId: space, toProfileId: target)
        try await assertReplayed(live)
    }

    private func isClosed(_ session: SpaceSessionWindowController) -> Bool {
        !BrowserWindowControllersManager.shared.getAllWindows().contains { $0 === session }
    }

    private func waitUntil(_ what: String, timeout: Duration = .seconds(5), file: StaticString = #filePath,
                           line: UInt = #line, _ condition: () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                XCTFail("timed out: \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func drain() async {
        let drained = expectation(description: "Drain UI updates")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }
}
