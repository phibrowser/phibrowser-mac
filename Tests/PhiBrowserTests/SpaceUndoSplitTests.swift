// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class SpaceUndoSplitTests: XCTestCase {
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

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
    }

    /// Drags `tabId` the way the sidebar does: a split pane takes its split along.
    private func drag(_ tabId: Int, to index: Int) {
        let reorder = state.tabReorderSnapshot([tabId])
        guard let from = order.firstIndex(of: tabId) else { return XCTFail("tab \(tabId) not listed") }
        state.moveNormalTabLocally(from: from, to: index, syncChromiumOrder: false)
        state.recordTabReorder(since: reorder)
    }

    func testSplitDragIsUndoneAndRedone() async {
        state.handleSplitCreated(splitId: "s", tabIds: [2, 3], layout: .vertical, fractions: [0.5, 0.5])
        drag(2, to: 5)
        XCTAssertEqual(order, [1, 4, 5, 2, 3])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move Split")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        XCTAssertEqual(state.splitGroup(forTabId: 2)?.tabIds, [2, 3])
        await perform(redo: true)
        XCTAssertEqual(order, [1, 4, 5, 2, 3])
    }

    func testSplitDissolvedSinceMovesItsTabsBack() async {
        state.handleSplitCreated(splitId: "s", tabIds: [2, 3], layout: .vertical, fractions: [0.5, 0.5])
        drag(3, to: 0)
        XCTAssertEqual(order, [2, 3, 1, 4, 5])
        state.handleSplitRemoved(splitId: "s")

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
    }

    func testTabThatWouldLandInsideASplitIsNotMoved() async {
        drag(3, to: 5)
        XCTAssertEqual(order, [1, 2, 4, 5, 3])
        state.handleSplitCreated(splitId: "s", tabIds: [2, 4], layout: .vertical, fractions: [0.5, 0.5])

        await perform(redo: false)
        XCTAssertEqual(order, [1, 2, 4, 5, 3])
        XCTAssertFalse(SpaceUndoCenter.shared.canPerform(redo: false, in: undoWindow))
    }
}

/// A split moving between the tab list, the pinned tabs and the bookmarks.
@MainActor
final class SpaceUndoSplitMoveTests: XCTestCase {
    private var store: LocalStore!
    private var directory: URL!
    private var state: BrowserState!
    private var undoWindow: TestUndoWindow!

    private var manager: BookmarkManager { state.bookmarkManager }
    private var split: SplitGroup? { state.splitGroup(forId: "s") }
    private var isBound: Bool { state.splitBookmarkBindings.values.contains("s") }
    private var pinnedURLs: [String?] { state.pinnedTabs.map(\.url) }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory,
                           presentsCompatibilityAlerts: false)
        let main = try XCTUnwrap(store.getMainContext())
        main.insert(ProfileModel(profileId: "p"))
        main.insert(SpaceModel(spaceId: "a", profileId: "p", name: "a",
                               colorHex: "#000000", iconName: "star", sortOrder: 0))
        try main.save()
        state = BrowserState(windowId: -302, localStore: store, profileId: "p", spaceId: "a")
        for id in 1...3 {
            let url = "https://e\(id).example"
            let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: url, title: "e\(id)")
            state.tabs.append(Tab(guid: id, url: url, isActive: false, index: id - 1,
                                  webContentView: wrapper, customGuid: nil))
        }
        state.updateNormalTabs()
        state.handleSplitCreated(splitId: "s", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
        _ = manager
        await settle()
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        undoWindow = nil
        clearPinnedTabScopeMirrorDefaults()
        state = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func settle() async {
        await Task.yield()
        await store.performBackgroundWriteAndWait { _ in }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
        await settle()
    }

    private var undoTitle: String? { SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow) }

    func testSplitPinIsUndoneAndRedone() async {
        state.toggleSplitPinStatus("s")
        await settle()
        XCTAssertEqual(split?.isPinned, true)
        XCTAssertEqual(state.pinnedTabs.count, 2)
        XCTAssertEqual(undoTitle, "Undo Pin Split")

        await perform(redo: false)
        XCTAssertEqual(split?.isPinned, false)
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        XCTAssertEqual(state.normalTabs.map(\.guid), [1, 2, 3])

        await perform(redo: true)
        XCTAssertEqual(split?.isPinned, true)
        XCTAssertEqual(pinnedURLs, ["https://e1.example", "https://e2.example"])
    }

    func testSplitUnpinIsUndoneAndRedone() async {
        state.toggleSplitPinStatus("s")
        await settle()
        undoWindow.undoHistory.removeAll()
        state.toggleSplitPinStatus("s")
        await settle()
        XCTAssertEqual(split?.isPinned, false)
        XCTAssertEqual(undoTitle, "Undo Unpin Split")

        await perform(redo: false)
        XCTAssertEqual(split?.isPinned, true)
        XCTAssertEqual(state.pinnedTabs.count, 2)

        await perform(redo: true)
        XCTAssertEqual(split?.isPinned, false)
        XCTAssertTrue(state.pinnedTabs.isEmpty)
    }

    func testPinnedSplitReorderIsUndoneAndRedone() async throws {
        state.toggleTabPinStatus(3, guidInDB: nil)
        await settle()
        state.toggleSplitPinStatus("s")
        await settle()
        let order = pinnedURLs
        XCTAssertEqual(order, ["https://e3.example", "https://e1.example", "https://e2.example"])
        undoWindow.undoHistory.removeAll()

        state.movePinnedTab(tab: state.pinnedTabs[1], to: 0, selectAfterMove: false)
        await settle()
        XCTAssertEqual(pinnedURLs, ["https://e1.example", "https://e2.example", "https://e3.example"])
        XCTAssertEqual(undoTitle, "Undo Move Pinned Tab")

        await perform(redo: false)
        XCTAssertEqual(pinnedURLs, order)
        await perform(redo: true)
        XCTAssertEqual(pinnedURLs, ["https://e1.example", "https://e2.example", "https://e3.example"])
    }

    func testSplitDraggedToBookmarksIsUndoneAndRedone() async throws {
        let pane = try XCTUnwrap(state.tabs.first { $0.guid == 1 })
        XCTAssertTrue(state.addSplitBookmarkFromTab(pane))
        await settle()
        XCTAssertTrue(isBound)
        XCTAssertEqual(manager.rootFolder.children.count, 1)
        XCTAssertEqual(undoTitle, "Undo Move to Bookmarks")

        await perform(redo: false)
        XCTAssertFalse(isBound)
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
        XCTAssertEqual(state.normalTabs.map(\.guid), [1, 2, 3])

        await perform(redo: true)
        XCTAssertTrue(isBound)
        XCTAssertEqual(manager.rootFolder.children.count, 1)
        XCTAssertEqual(manager.rootFolder.children.first?.secondaryUrl, "https://e2.example")
    }

    func testBoundSplitBookmarkMovedToTabsIsUndoneAndRedone() async throws {
        let pane = try XCTUnwrap(state.tabs.first { $0.guid == 1 })
        state.addSplitBookmarkFromTab(pane)
        await settle()
        undoWindow.undoHistory.removeAll()
        let bookmark = try XCTUnwrap(manager.rootFolder.children.first)

        state.moveBookmarkOut(bookmark, toNormalTabs: 0)
        await settle()
        XCTAssertFalse(isBound)
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
        XCTAssertEqual(undoTitle, "Undo Move to Tabs")

        await perform(redo: false)
        XCTAssertTrue(isBound)
        XCTAssertEqual(manager.rootFolder.children.count, 1)

        await perform(redo: true)
        XCTAssertFalse(isBound)
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
    }
}
