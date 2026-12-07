// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class SpaceUndoTabGroupTests: XCTestCase {
    private var directory: URL!
    private var store: LocalStore!
    private var bridge: FakeTabGroupBridge!
    private var state: BrowserState!
    private var undoWindow: TestUndoWindow!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        bridge = FakeTabGroupBridge()
        state = BrowserState(windowId: 1, localStore: store, profileId: "Default", spaceId: "space-a",
                             tabGroupBridge: bridge)
        state.tabs = (1...5).map { Tab(guid: $0, url: "https://e\($0).example", isActive: false, index: $0 - 1) }
        state.updateNormalTabs()
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        undoWindow = nil
        state = nil
        bridge = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var order: [Int] { state.normalTabs.map(\.guid) }
    private var undoTitle: String? { SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow) }

    private func makeGroup(_ token: String, _ tabIds: [Int], title: String = "Work", color: GroupColor = .blue) {
        state.handleTabGroupCreated(token: token, title: title, color: color, isCollapsed: false,
                                    initialTabIds: tabIds)
        state.updateNormalTabs()
    }

    /// What a drag or a menu item does: move, set the groups, record.
    private func regroup(_ tabIds: [Int], to index: Int? = nil, into token: String?, actionName: String? = nil) {
        let snapshot = state.tabReorderSnapshot(tabIds)
        if let index {
            state.moveNormalTabsLocally(tabIds: tabIds, to: index, syncChromiumOrder: false)
        }
        state.applyOptimisticGroupMembership(updates: tabIds.map { ($0, token) })
        state.recordTabReorder(since: snapshot, actionName: actionName)
    }

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
    }

    // MARK: Title and color

    func testRenameIsUndoneAndRedone() async throws {
        makeGroup("G", [2, 3])
        state.renameGroup("G", to: "Trip")
        let group = try XCTUnwrap(state.groups["G"])
        XCTAssertEqual(group.title, "Trip")
        XCTAssertEqual(undoTitle, "Undo Rename Group")

        await perform(redo: false)
        XCTAssertEqual(group.title, "Work")
        await perform(redo: true)
        XCTAssertEqual(group.title, "Trip")
        XCTAssertEqual(bridge.titles, ["Trip", "Work", "Trip"])
    }

    func testRenamedAgainSinceIsNotOverwritten() async throws {
        makeGroup("G", [2, 3])
        state.renameGroup("G", to: "Trip")
        state.handleTabGroupVisualDataChanged(token: "G", title: "Other", color: .blue, isCollapsed: false)

        await perform(redo: false)
        XCTAssertEqual(try XCTUnwrap(state.groups["G"]).title, "Other")
    }

    func testColorChangeIsUndone() async throws {
        makeGroup("G", [2, 3])
        state.setGroupColor("G", to: .red)
        XCTAssertEqual(undoTitle, "Undo Change Group Color")

        await perform(redo: false)
        XCTAssertEqual(try XCTUnwrap(state.groups["G"]).color, .blue)
        XCTAssertEqual(bridge.colors, [.red, .blue])
    }

    // MARK: Whole group

    func testGroupDragIsUndoneAndRedone() async {
        makeGroup("G", [2, 3])
        state.moveNormalTabSlice(memberIds: [2, 3], to: 5)
        XCTAssertEqual(order, [1, 4, 5, 2, 3])
        XCTAssertEqual(undoTitle, "Undo Move Group")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        await perform(redo: true)
        XCTAssertEqual(order, [1, 4, 5, 2, 3])
    }

    // MARK: Membership

    func testTabDraggedOutOfAGroupGoesBackIntoIt() async {
        makeGroup("G", [2, 3])
        regroup([3], to: 5, into: nil)
        XCTAssertEqual(order, [1, 2, 4, 5, 3])
        XCTAssertEqual(undoTitle, "Undo Move Tab")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        XCTAssertEqual(state.groupToken(ofTab: 3), "G")
        XCTAssertEqual(bridge.adds.map(\.tabIds), [[3]])

        await perform(redo: true)
        XCTAssertEqual(order, [1, 2, 4, 5, 3])
        XCTAssertNil(state.groupToken(ofTab: 3))
        XCTAssertEqual(bridge.removes, [[3]])
    }

    func testTabDraggedIntoAGroupGoesBackOut() async {
        makeGroup("G", [2, 3])
        regroup([5], to: 2, into: "G")
        XCTAssertEqual(order, [1, 2, 5, 3, 4])

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        XCTAssertNil(state.groupToken(ofTab: 5))
        XCTAssertEqual(bridge.removes, [[5]])
    }

    func testReorderInsideAGroupIsRecorded() async {
        makeGroup("G", [2, 3, 4])
        regroup([4], to: 1, into: "G")
        XCTAssertEqual(order, [1, 4, 2, 3, 5])

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        XCTAssertTrue(bridge.adds.isEmpty && bridge.removes.isEmpty)
    }

    func testGroupThatClosedIsRecreatedWithItsLook() async {
        makeGroup("G", [2], title: "Solo", color: .red)
        regroup([2], to: 5, into: nil)
        state.handleTabGroupClosed(token: "G")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        XCTAssertEqual(bridge.creates.map(\.tabIds), [[2]])
        XCTAssertEqual(bridge.creates.first?.title, "Solo")
        XCTAssertEqual(bridge.createdColors, [.red])
        XCTAssertEqual(state.groupToken(ofTab: 2), "NEWGROUPTOKEN")

        makeGroup("NEWGROUPTOKEN", [2], title: "Solo", color: .red)
        await perform(redo: true)
        XCTAssertNil(state.groupToken(ofTab: 2))
        await perform(redo: false)
        XCTAssertEqual(bridge.adds.map(\.token), ["NEWGROUPTOKEN"])
    }

    func testUngroupIsUndone() async {
        makeGroup("G", [2, 3])
        regroup([2, 3], into: nil, actionName: TabGroupActionName.ungroup)
        XCTAssertEqual(undoTitle, "Undo Ungroup Tabs")
        state.handleTabGroupClosed(token: "G")

        await perform(redo: false)
        XCTAssertEqual(bridge.creates.map(\.tabIds), [[2, 3]])
        XCTAssertEqual(state.groupToken(ofTab: 2), "NEWGROUPTOKEN")
        XCTAssertEqual(state.groupToken(ofTab: 3), "NEWGROUPTOKEN")
    }

    func testNewGroupIsUndone() async {
        regroup([2, 4], into: "N", actionName: TabGroupActionName.groupTabs)
        XCTAssertEqual(order, [1, 3, 4, 2, 5])
        XCTAssertEqual(undoTitle, "Undo Group Tabs")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        XCTAssertNil(state.groupToken(ofTab: 2))
        XCTAssertNil(state.groupToken(ofTab: 4))
    }

    func testTabThatWouldLandInsideAnotherGroupIsNotMoved() async {
        regroup([3], to: 5, into: nil)
        makeGroup("G", [2, 4])
        XCTAssertEqual(order, [1, 2, 4, 5, 3])

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 4, 5, 3])
        XCTAssertFalse(SpaceUndoCenter.shared.canPerform(redo: false, in: undoWindow))
    }
}
