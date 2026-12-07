// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class SpaceUndoTabReorderTests: XCTestCase {
    private var directory: URL!
    private var store: LocalStore!
    private var state: BrowserState!
    private var undoWindow: TestUndoWindow!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        state = BrowserState(windowId: 1, localStore: store, profileId: "Default", spaceId: "space-a")
        state.tabs = (1...5).map { Tab(guid: $0, url: "https://e\($0).example", isActive: false, index: $0 - 1) }
        state.updateNormalTabs()
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        undoWindow = nil
        state = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var order: [Int] { state.normalTabs.map(\.guid) }

    private func drag(_ ids: [Int], to index: Int) {
        let reorder = state.tabReorderSnapshot(ids)
        state.moveNormalTabsLocally(tabIds: ids, to: index, syncChromiumOrder: false)
        state.recordTabReorder(since: reorder)
    }

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
    }

    func testSingleTabReorderIsUndoneAndRedone() async {
        drag([1], to: 4)
        XCTAssertEqual(order, [2, 3, 4, 1, 5])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move Tab")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        await perform(redo: true)
        XCTAssertEqual(order, [2, 3, 4, 1, 5])
    }

    func testSeveralTabsGoBackToTheirOwnPlaces() async {
        drag([2, 4], to: 0)
        XCTAssertEqual(order, [2, 4, 1, 3, 5])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move Tabs")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
    }

    func testTabClosedSinceIsSkipped() async {
        drag([1], to: 5)
        state.tabs.removeAll { $0.guid == 3 }
        state.updateNormalTabs()

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 4, 5])
    }

    func testUnchangedOrderIsNotRecorded() {
        drag([2], to: 1)
        XCTAssertFalse(SpaceUndoCenter.shared.canPerform(redo: false, in: undoWindow))
    }

    func testGroupedTabIsNotRecorded() {
        state.tabs.first { $0.guid == 1 }?.groupToken = "group"
        drag([1], to: 4)
        XCTAssertFalse(SpaceUndoCenter.shared.canPerform(redo: false, in: undoWindow))
    }

    func testTabThatJoinedAGroupSinceIsNotMoved() async {
        drag([1], to: 4)
        state.tabs.first { $0.guid == 1 }?.groupToken = "group"

        await perform(redo: false)
        XCTAssertEqual(order, [2, 3, 4, 1, 5])
        XCTAssertFalse(SpaceUndoCenter.shared.canPerform(redo: false, in: undoWindow))
    }
}
