// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import ObjectiveC
import SwiftData
import XCTest
@testable import Phi

/// Records the window-close calls a slot makes over the bridge, in order, and
/// forwards everything else to the live bridge. The closes are recorded, not
/// forwarded: the window ids are fake.
private final class WindowCloseBridgeStub: NSObject {
    enum Call: Hashable {
        case closeRecord(windowIds: [Int], front: Int, ghosts: [Int] = [])
        case clearCloseRecord(windowIds: [Int], ghosts: [Int] = [])
        case closeWindow(Int)
        case closeGroup([Int])
        case dropGhost(Int)
        case markRecordsNothing(Int)
    }

    var calls: [Call] = []
    var forwardingBridge: PhiChromiumBridgeProtocol?

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || forwardingBridge?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { forwardingBridge }

    @objc(setWindowCloseId:forWindowIds:frontWindowId:parkedGhosts:)
    func setWindowCloseId(_ closeId: String, forWindowIds windowIds: [NSNumber], frontWindowId: Int64,
                          parkedGhosts: [[String: Any]]?) {
        let ids = windowIds.map(\.intValue).sorted()
        let ghosts = (parkedGhosts ?? []).compactMap { $0["windowId"] as? Int }.sorted()
        calls.append(closeId.isEmpty ? .clearCloseRecord(windowIds: ids, ghosts: ghosts)
                                     : .closeRecord(windowIds: ids, front: Int(frontWindowId), ghosts: ghosts))
    }

    @objc(ensureProfileLoaded:completion:)
    func ensureProfileLoaded(_ profileId: String, completion: @escaping (Bool) -> Void) {
        completion(true)
    }

    @objc(dropGhostWindow:profileId:completion:)
    func dropGhostWindow(_ windowId: Int32, profileId: String, completion: ((Bool) -> Void)?) {
        calls.append(.dropGhost(Int(windowId)))
        completion?(true)
    }

    @objc(markWindowRecordsNothingOnClose:)
    func markWindowRecordsNothingOnClose(_ windowId: Int64) {
        calls.append(.markRecordsNothing(Int(windowId)))
    }

    /// Every window stays open: the cascade reads as vetoed.
    @objc(windowCloseStateForWindowId:)
    func windowCloseState(forWindowId windowId: Int64) -> PhiWindowCloseState {
        .notAttempting
    }

    /// Answers the group close in flight; unanswered, a page's prompt is up.
    private(set) var answerGroupClose: ((Bool) -> Void)?

    @objc(closeWindowGroup:completion:)
    func closeWindowGroup(_ windowIds: [NSNumber], completion: @escaping (Bool) -> Void) {
        calls.append(.closeGroup(windowIds.map(\.intValue)))
        answerGroupClose = completion
    }

    @objc(executeCommand:windowId:)
    func executeCommand(_ commandId: Int32, windowId: Int64) {
        if commandId == Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue) {
            calls.append(.closeWindow(Int(windowId)))
        }
    }
}

/// A framework built before the close record took parked ghosts: it knows
/// only the first selector.
private final class LegacyCloseRecordBridgeStub: NSObject {
    var records: [[Int]] = []

    @objc(setWindowCloseId:forWindowIds:frontWindowId:)
    func setWindowCloseId(_ closeId: String, forWindowIds windowIds: [NSNumber], frontWindowId: Int64) {
        records.append(windowIds.map(\.intValue))
    }
}

/// Undo Close of a Window that closed as a whole (ADR 0013), Mac half: the
/// close record goes out before the cascade's first close, and the windows
/// Chromium brings back under one close id land in one Window, the front one
/// presented, until the set settles.
@MainActor
final class WindowCloseUndoRoutingTests: XCTestCase {
    private var account: Account!
    private var directory: URL!
    private var manager: SpaceManager!
    private var originalBridge: PhiChromiumBridgeProtocol?
    private var previousLayout: Any?
    private var nextWindowId = 123458000
    private let second = "second"
    /// A Space bound to another Profile than the other two.
    private let otherProfileSpace = "other-profile"
    private let otherProfile = "Profile 2"
    private let agentSpace = "agent"
    /// A Space a closed Window had, deleted since: no Space carries its id.
    private let deletedSpace = "deleted"

    override func setUp() async throws {
        originalBridge = ChromiumLauncher.sharedInstance().bridge
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        account = Account(userID: "window-close-undo-test-\(UUID().uuidString)")
        account.localStorage = LocalStore(account: account, storeDirectoryURL: directory,
                                          presentsCompatibilityAlerts: false)
        let context = try XCTUnwrap(account.localStorage.getMainContext())
        for (index, id) in [LocalStore.defaultSpaceId, second].enumerated() {
            context.insert(SpaceModel(spaceId: id, profileId: "Default", name: id,
                                      colorHex: "#123456", iconName: "circle", sortOrder: index))
        }
        context.insert(SpaceModel(spaceId: otherProfileSpace, profileId: otherProfile, name: otherProfileSpace,
                                  colorHex: "#123456", iconName: "circle", sortOrder: 2))
        context.insert(SpaceModel(spaceId: agentSpace, profileId: "Default", name: "R1",
                                  colorHex: AgentSpaceManager.spaceColorHex,
                                  iconName: AgentSpaceManager.spaceIconName, sortOrder: 3))
        try context.save()
        manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: account)
        await drain()
    }

    override func tearDown() async throws {
        ChromiumLauncher.sharedInstance().bridge = originalBridge
        manager.discardSpacePrewarm()
        for slot in manager.slots { slot.closeShellIfPresent() }
        await drain()
        manager = nil
        try await account.localStorage.closeForAccountDirectoryRemoval()
        for url in [directory, account.userDataStorage].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        account = nil
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
    }

    // MARK: - Routing

    func testMembersOfOneWindowCloseShareTheSlotTheFirstMinted() {
        let front = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: "close-1")
        let sibling = manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: "close-1")

        XCTAssertTrue(front === sibling)
        XCTAssertEqual(front.activeSpaceId, LocalStore.defaultSpaceId)
        XCTAssertEqual(manager.slots.count, 1)
    }

    func testAnotherWindowCloseGetsItsOwnSlot() {
        let first = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: "close-1")
        let other = manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: "close-2")

        XCTAssertFalse(first === other)
    }

    func testSettledEndsRouting() {
        let before = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: "close-1")
        manager.windowCloseSetDidSettle("close-1")
        let after = manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: "close-1")

        XCTAssertFalse(before === after)
    }

    func testARemovedSlotIsNotJoined() {
        let gone = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: "close-1")
        manager.removeSlot(gone)
        let late = manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: "close-1")

        XCTAssertFalse(gone === late)
        XCTAssertEqual(manager.slots.count, 1)
    }

    func testAWindowWithoutACloseIdOpensItsOwnWindowOnItsSpace() {
        let first = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: nil)
        let other = manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: nil)

        XCTAssertFalse(first === other)
        XCTAssertEqual(other.activeSpaceId, second)
    }

    func testFrontMemberIsPresentedAndSiblingStaysHidden() throws {
        let slot = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: "close-1")
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        XCTAssertTrue(manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: "close-1") === slot)
        let sibling = arrive(in: slot, spaceId: second)

        // Chromium shows every window it restores, one marked concealed only
        // without activating it; that show is not the user switching to it.
        slot.presentRequestedSession(sibling, activate: false)

        XCTAssertTrue(slot.visibleController === front)
        XCTAssertTrue(slot.windowController(for: second) === sibling)
    }

    func testAMemberOfAnotherProfileJoinsTheSlotTheFrontMinted() throws {
        let slot = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: "close-1")
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)

        // The coordinator resolves a restored window's Space against its own
        // Profile before routing it by its close id.
        let target = try XCTUnwrap(manager.restoredSpaceTarget(otherProfileSpace, profileId: otherProfile))
        XCTAssertEqual(target, otherProfileSpace)
        XCTAssertTrue(manager.slotForTabRestoredWindow(spaceId: target, windowCloseId: "close-1") === slot)
        let sibling = arrive(in: slot, spaceId: target, profileId: otherProfile)
        // Chromium shows a window marked concealed without activating it.
        slot.presentRequestedSession(sibling, activate: false)

        XCTAssertEqual(manager.slots.count, 1)
        XCTAssertTrue(slot.visibleController === front)
        XCTAssertTrue(slot.windowController(for: otherProfileSpace) === sibling)
    }

    // MARK: - Members that cannot come back

    func testAMemberOnADeletedSpaceIsDiscarded() {
        XCTAssertTrue(manager.discardsWindowCloseMember(
            restoredSpaceId: deletedSpace, profileId: "Default", windowCloseId: "close-1"))
    }

    func testAMemberOnAnAgentSpaceIsDiscarded() {
        XCTAssertTrue(manager.discardsWindowCloseMember(
            restoredSpaceId: agentSpace, profileId: "Default", windowCloseId: "close-1"))
    }

    /// The member's Space was moved to another Profile after the close: its
    /// tabs belong to the old Profile, and any Space of that Profile is
    /// another Space, so it is discarded like a member of a deleted Space.
    func testAMemberWhoseSpaceMovedToAnotherProfileIsDiscarded() {
        XCTAssertTrue(manager.discardsWindowCloseMember(
            restoredSpaceId: otherProfileSpace, profileId: "Default", windowCloseId: "close-1"))
    }

    func testAMemberOnALiveSpaceIsKept() {
        XCTAssertFalse(manager.discardsWindowCloseMember(
            restoredSpaceId: second, profileId: "Default", windowCloseId: "close-1"))
    }

    /// A window that is no member of a window close keeps today's fallback.
    func testAWindowWithoutACloseIdIsNeverDiscarded() {
        XCTAssertFalse(manager.discardsWindowCloseMember(
            restoredSpaceId: deletedSpace, profileId: "Default", windowCloseId: nil))
    }

    func testADiscardedMemberIsMarkedToRecordNothingBeforeItCloses() throws {
        let bridge = try installBridge()

        SpaceManager.closeDiscardedWindow(windowId: 7, recordsNothing: true,
                                          bridge: ChromiumLauncher.sharedInstance().bridge)

        XCTAssertEqual(bridge.calls, [.markRecordsNothing(7), .closeWindow(7)])
    }

    func testAWindowDiscardedForAnotherReasonStillRecords() throws {
        let bridge = try installBridge()

        SpaceManager.closeDiscardedWindow(windowId: 7, recordsNothing: false,
                                          bridge: ChromiumLauncher.sharedInstance().bridge)

        XCTAssertEqual(bridge.calls, [.closeWindow(7)])
    }

    /// Deleting a Space marks each of its windows before it closes, so
    /// Chromium keeps no session record of a window no Space can show again.
    func testClosingTheWindowsOfADeletedSpaceMarksThemToRecordNothing() throws {
        let bridge = try installBridge()
        let slot = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: nil)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        _ = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        let doomed = arrive(in: slot, spaceId: second)

        manager.closeSpaceWindows(spaceId: second, recordsNothing: true)

        XCTAssertEqual(markCalls(bridge), [.markRecordsNothing(doomed.windowId)])
    }

    /// A Space that stays (an agent task ended, a remote hide that may be
    /// undone) keeps its windows' records.
    func testClosingTheWindowsOfASpaceThatStaysMarksNothing() throws {
        let bridge = try installBridge()
        let slot = manager.slotForTabRestoredWindow(spaceId: LocalStore.defaultSpaceId, windowCloseId: nil)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        _ = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        _ = arrive(in: slot, spaceId: second)

        manager.closeSpaceWindows(spaceId: second)

        // The close ran (synchronously: the Space was not on screen), so the
        // absence below is not just a close that has yet to happen.
        XCTAssertNil(slot.windowController(for: second))
        XCTAssertEqual(markCalls(bridge), [])
    }

    /// The front member's Space was deleted: it is discarded, and the next
    /// member to arrive opens the Window on its own Space, presented, with
    /// no Space instance for the deleted one.
    func testAnUnusableFrontLeavesTheWindowToTheNextMember() {
        XCTAssertTrue(manager.discardsWindowCloseMember(
            restoredSpaceId: deletedSpace, profileId: "Default", windowCloseId: "close-1"))

        let slot = manager.slotForTabRestoredWindow(spaceId: second, windowCloseId: "close-1")
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let sibling = arrive(in: slot, spaceId: second)

        XCTAssertEqual(manager.slots.count, 1)
        XCTAssertEqual(slot.activeSpaceId, second)
        XCTAssertTrue(slot.visibleController === sibling)
        XCTAssertEqual(Array(slot.windowsBySpaceId.keys), [second])
    }

    // MARK: - Close record

    func testCloseRecordIsSentBeforeTheCascadesFirstClose() throws {
        let bridge = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        let sibling = arrive(in: slot, spaceId: second)
        slot.presentRequestedSession(front, activate: false)
        XCTAssertTrue(slot.visibleController === front)

        XCTAssertFalse(slot.shellRequestedClose())

        XCTAssertEqual(bridge.calls, [
            .closeRecord(windowIds: [front.windowId, sibling.windowId].sorted(), front: front.windowId),
            .closeGroup([front.windowId, sibling.windowId]),
        ])
    }

    func testAVetoedCascadeTakesTheCloseRecordBackAndKeepsEverySpace() throws {
        let bridge = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        let sibling = arrive(in: slot, spaceId: second)
        let ids = [front.windowId, sibling.windowId].sorted()

        XCTAssertFalse(slot.shellRequestedClose())
        try XCTUnwrap(bridge.answerGroupClose)(false)

        XCTAssertEqual(bridge.calls.last, .clearCloseRecord(windowIds: ids))
        XCTAssertFalse(slot.isTearingDown)
        XCTAssertEqual(Set(slot.windowsBySpaceId.keys), [LocalStore.defaultSpaceId, second])
    }

    /// ⇧⌘W resolves to Chromium's command, which would close one Space alone.
    func testTheCloseWindowCommandClosesEverySpaceAsOneGroup() throws {
        let bridge = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        let shell = slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        let sibling = arrive(in: slot, spaceId: second)
        slot.presentRequestedSession(front, activate: false)

        XCTAssertTrue(CommandDispatcher.dispatchCommand(
            Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue), window: shell.window))

        XCTAssertEqual(bridge.calls.last, .closeGroup([front.windowId, sibling.windowId]))
        XCTAssertFalse(bridge.calls.contains(.closeWindow(front.windowId)))
    }

    func testClosingDuringPageFullscreenExitWaitsForTheNativeWindow() throws {
        try checkCloseDuringFullscreenExit(failed: false)
    }

    func testFailedFullscreenTransitionStillClosesTheDrainedWindow() throws {
        try checkCloseDuringFullscreenExit(failed: true)
    }

    private func checkCloseDuringFullscreenExit(failed: Bool) throws {
        let bridge = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        let window = slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700)).window
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        slot.presentRequestedSession(front, activate: false)
        XCTAssertFalse(slot.shellRequestedClose())
        window.delegate?.windowWillExitFullScreen?(Notification(name: NSWindow.willExitFullScreenNotification,
                                                                object: window))
        try XCTUnwrap(bridge.answerGroupClose)(true)
        slot.unregisterWindow(front, for: front.spaceId)

        XCTAssertNil(slot.shell)
        XCTAssertNotNil(window.delegate)
        XCTAssertFalse(window.delegate?.windowShouldClose?(window) ?? true)
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        if failed {
            window.delegate?.windowDidFailToExitFullScreen?(window)
        } else {
            window.delegate?.windowDidExitFullScreen?(Notification(name: NSWindow.didExitFullScreenNotification,
                                                                    object: window))
        }
        XCTAssertNil(window.delegate)
        wait(for: [closed], timeout: 1)
    }

    /// A quit closes the windows itself and answers the group close with false.
    func testAQuitClosingThePresentedSpaceDoesNotPresentASibling() throws {
        let bridge = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        arrive(in: slot, spaceId: second)
        slot.presentRequestedSession(front, activate: false)
        manager.markTerminating()

        slot.unregisterWindow(front, for: LocalStore.defaultSpaceId)
        try XCTUnwrap(bridge.answerGroupClose)(false)

        XCTAssertTrue(slot.isTearingDown)
        XCTAssertNil(slot.visibleController)
        XCTAssertEqual(slot.activeSpaceId, LocalStore.defaultSpaceId)
    }

    /// Every page agreed, then one that took its handler late kept its window.
    func testAWindowKeptAfterTheGroupAgreedEndsTheCascade() async throws {
        let bridge = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)

        XCTAssertFalse(slot.shellRequestedClose())
        try XCTUnwrap(bridge.answerGroupClose)(true)
        XCTAssertTrue(slot.isTearingDown)
        try await Task.sleep(for: .seconds(2.5))

        XCTAssertFalse(slot.isTearingDown)
        XCTAssertEqual(bridge.calls.last, .clearCloseRecord(windowIds: [front.windowId]))
    }

    func testAnUnansweredPromptKeepsTheCascadeWaiting() async throws {
        _ = try installBridge()
        let slot = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        arrive(in: slot, spaceId: LocalStore.defaultSpaceId)

        XCTAssertFalse(slot.shellRequestedClose())
        try await Task.sleep(for: .seconds(2.5))

        XCTAssertTrue(slot.isTearingDown)
    }

    // MARK: - Parked ghosts

    /// After a reopen the Window's sibling Space is still parked. Closing the
    /// Window takes it along in the close record, and a veto takes it back.
    func testCloseRecordCarriesTheWindowsParkedGhost() async throws {
        let (slot, front) = try await reopenWithSiblingParked()
        let bridge = try installBridge()

        XCTAssertFalse(slot.shellRequestedClose())

        XCTAssertEqual(bridge.calls.first,
                       .closeRecord(windowIds: [front.windowId], front: front.windowId, ghosts: [Self.parkedWindowId]))
        XCTAssertEqual(slot.windowCloseGhostWindowIds, [Self.parkedWindowId])
        try XCTUnwrap(bridge.answerGroupClose)(false)
        XCTAssertEqual(bridge.calls.last,
                       .clearCloseRecord(windowIds: [front.windowId], ghosts: [Self.parkedWindowId]))
        XCTAssertTrue(slot.windowCloseGhostWindowIds.isEmpty)
    }

    /// The closed Window's slot goes away while another Window stays open, so
    /// its parked ghosts are retired. The one its close took along leaves
    /// this side's record only; Chromium keeps it for the Undo Close.
    func testRemovingTheSlotKeepsChromiumsRecordOfTheGhostItsCloseTookAlong() async throws {
        let (slot, _) = try await reopenWithSiblingParked()
        let other = manager.createSlot(initialSpaceId: LocalStore.defaultSpaceId)
        other.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        arrive(in: other, spaceId: LocalStore.defaultSpaceId)
        let bridge = try installBridge()
        XCTAssertFalse(slot.shellRequestedClose())

        manager.removeSlot(slot)

        XCTAssertNil(manager.parkedGhostWindowId(forSpaceId: second))
        XCTAssertFalse(bridge.calls.contains(.dropGhost(Self.parkedWindowId)))
    }

    func testAFrameworkWithoutTheGhostSelectorGetsTheRecordWithoutGhosts() throws {
        let bridge = LegacyCloseRecordBridgeStub()
        class_addProtocol(LegacyCloseRecordBridgeStub.self,
                          try XCTUnwrap(objc_getProtocol("PhiChromiumBridgeProtocol")))
        let ghosts: [[String: Any]] = [["windowId": 7, "spaceId": second, "profileId": "Default"]]

        let kept = SpaceManager.sendWindowCloseRecord(
            "close-1", windowIds: [5], frontWindowId: 5, parkedGhosts: ghosts,
            bridge: try XCTUnwrap(bridge as? PhiChromiumBridgeProtocol))

        XCTAssertTrue(kept.isEmpty)
        XCTAssertEqual(bridge.records, [[5]])
    }

    // MARK: - Helpers

    private static let presentedWindowId = 101
    private static let parkedWindowId = 102

    /// A reopen that replayed the Window's presented Space and parked its
    /// sibling: the saved entry names both, the replayed window claims it,
    /// and the park receipt records the sibling as a ghost.
    private func reopenWithSiblingParked() async throws -> (SpaceWindowSlot, SpaceSessionWindowController) {
        manager.discardSpacePrewarm()
        XCTAssertTrue(account.userDefaults.set([[
            "activeSpaceId": LocalStore.defaultSpaceId, "isLandingEntry": true,
            "windowMap": ["\(Self.presentedWindowId)": LocalStore.defaultSpaceId,
                          "\(Self.parkedWindowId)": second],
        ]], forKey: .slotsRestoreSnapshot))
        manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: account)
        await drain()
        let claim = try XCTUnwrap(manager.claimRestoredWindow(
            forRestoredFromWindowId: Self.presentedWindowId, profileId: "Default", arrivingWindowId: 201))
        let slot = claim.slot
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let front = arrive(in: slot, spaceId: LocalStore.defaultSpaceId)
        manager.applyColdStartParkedGhostReceipt(windowIdsByProfileId: ["Default": [Self.parkedWindowId]])
        XCTAssertEqual(manager.parkedGhostWindowId(forSpaceId: second), Self.parkedWindowId)
        return (slot, front)
    }

    /// A window Chromium re-created for `spaceId` registering with `slot`, as
    /// the coordinator registers a member of a window close: siblings of the
    /// Space the slot opened on are marked for concealment first.
    @discardableResult
    private func arrive(in slot: SpaceWindowSlot, spaceId: String,
                        profileId: String = "Default") -> SpaceSessionWindowController {
        if SpaceWindowSlot.concealsRestoredSibling(isRestoredWindow: true,
                                                   slotActiveSpaceId: slot.activeSpaceId,
                                                   windowSpaceId: spaceId) {
            slot.markRestoredSiblingForConcealment(spaceId: spaceId)
        }
        nextWindowId += 1
        let state = BrowserState(windowId: nextWindowId, localStore: account.localStorage,
                                 profileId: profileId, spaceId: spaceId)
        state.tabs = [Tab(guid: nextWindowId, url: "https://example.test", isActive: true,
                          index: 0, title: spaceId)]
        state.updateNormalTabs()
        let session = SpaceSessionWindowController(window: slot.shell!.window, windowId: nextWindowId,
            profileId: state.profileId, spaceId: spaceId, account: account, slot: slot,
            browserState: state, dormant: true)
        slot.registerWindow(session, for: spaceId)
        return session
    }

    private func markCalls(_ bridge: WindowCloseBridgeStub) -> [WindowCloseBridgeStub.Call] {
        bridge.calls.filter {
            if case .markRecordsNothing = $0 { return true }
            return false
        }
    }

    private func installBridge() throws -> WindowCloseBridgeStub {
        let bridge = WindowCloseBridgeStub()
        bridge.forwardingBridge = originalBridge
        let bridgeProtocol = try XCTUnwrap(objc_getProtocol("PhiChromiumBridgeProtocol"))
        class_addProtocol(WindowCloseBridgeStub.self, bridgeProtocol)
        ChromiumLauncher.sharedInstance().bridge = try XCTUnwrap(bridge as? PhiChromiumBridgeProtocol)
        return bridge
    }

    private func drain() async {
        let drained = expectation(description: "Drain UI updates")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }
}
