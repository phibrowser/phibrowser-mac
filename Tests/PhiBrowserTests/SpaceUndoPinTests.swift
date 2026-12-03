// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class SpaceUndoPinTests: XCTestCase {
    private var store: LocalStore!
    private var directory: URL!
    private var state: BrowserState!
    private var tab: Tab!

    private var undoWindow: TestUndoWindow!
    private var isPinned: Bool { state.isPinnedRecordTab(tab) }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory,
                           presentsCompatibilityAlerts: false)
        state = BrowserState(windowId: 1, localStore: store, profileId: "Default", spaceId: "space-a")
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: "https://pin.example", title: nil)
        tab = Tab(guid: 1, url: wrapper.urlString, isActive: false, index: 0, webContentView: wrapper, customGuid: nil)
        state.tabs.append(tab)
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        undoWindow = nil
        clearPinnedTabScopeMirrorDefaults()
        tab = nil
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

    func testPinIsUndoneAndRedone() async {
        state.toggleTabPinStatus(1, guidInDB: nil)
        await settle()
        XCTAssertTrue(isPinned)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Pin Tab")

        await perform(redo: false)
        XCTAssertFalse(isPinned)
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        await perform(redo: true)
        XCTAssertTrue(isPinned)
        XCTAssertEqual(state.pinnedTabs.count, 1)
    }

    func testUnpinIsUndoneAndRedone() async {
        state.toggleTabPinStatus(1, guidInDB: nil)
        await settle()
        state.toggleTabPinStatus(1, guidInDB: tab.guidInLocalDB)
        await settle()
        XCTAssertFalse(isPinned)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Unpin Tab")

        await perform(redo: false)
        XCTAssertTrue(isPinned)
        await perform(redo: true)
        XCTAssertFalse(isPinned)
        XCTAssertTrue(state.pinnedTabs.isEmpty)
    }

    func testUndoingAnUnpinKeepsThePinsSavedAddress() async throws {
        state.toggleTabPinStatus(1, guidInDB: nil)
        await settle()
        tab.url = "https://navigated.example"
        state.toggleTabPinStatus(1, guidInDB: tab.guidInLocalDB)
        await settle()

        await perform(redo: false)
        XCTAssertEqual(state.pinnedTabs.first?.url, "https://pin.example")
    }

    @discardableResult
    private func addTab(_ guid: Int, url: String) -> Tab {
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: url, title: nil)
        let tab = Tab(guid: guid, url: url, isActive: false, index: state.tabs.count, webContentView: wrapper, customGuid: nil)
        state.tabs.append(tab)
        return tab
    }

    private var pinnedURLs: [String?] { state.pinnedTabs.map(\.url) }

    func testPinnedReorderIsUndoneAndRedone() async throws {
        addTab(2, url: "https://two.example")
        addTab(3, url: "https://three.example")
        for id in 1...3 {
            state.toggleTabPinStatus(id, guidInDB: nil)
            await settle()
        }
        let order = pinnedURLs
        XCTAssertEqual(order.count, 3)
        undoWindow.undoHistory.removeAll()

        state.movePinnedTab(tab: state.pinnedTabs[0], to: 3, selectAfterMove: false)
        await settle()
        XCTAssertEqual(pinnedURLs, [order[1], order[2], order[0]])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move Pinned Tab")

        await perform(redo: false)
        XCTAssertEqual(pinnedURLs, order)
        await perform(redo: true)
        XCTAssertEqual(pinnedURLs, [order[1], order[2], order[0]])
    }

    func testUnpinningAClosedPinIsUndone() async throws {
        state.toggleTabPinStatus(1, guidInDB: nil)
        await settle()
        let recordGuid = try XCTUnwrap(tab.guidInLocalDB)
        state.tabs.removeAll { $0.guid == 1 }
        undoWindow.undoHistory.removeAll()

        state.toggleTabPinStatus(1, guidInDB: recordGuid)
        await settle()
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        // Chromium would open the page as a new tab.
        let opened = addTab(2, url: "https://pin.example")
        state.recordClosedPinUnpin(ifOpenedAs: opened)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Unpin Tab")

        await perform(redo: false)
        XCTAssertTrue(state.isPinnedRecordTab(opened))
        XCTAssertEqual(state.pinnedTabs.first?.url, "https://pin.example")
    }

    func testUndoOfAPinWhoseTabWasUnpinnedElsewhereIsDropped() async {
        state.toggleTabPinStatus(1, guidInDB: nil)
        await settle()
        state.toggleTabPinStatus(1, guidInDB: tab.guidInLocalDB)
        await settle()
        XCTAssertNotNil(undoWindow.undoHistory.popTop(redo: false))
        let outcome = await SpaceUndoCenter.shared.perform(redo: false, in: undoWindow)
        XCTAssertEqual(outcome, .invalid)
    }

    func testPinningSeveralTabsIsOneStep() async throws {
        addTab(2, url: "https://two.example")
        addTab(3, url: "https://three.example")
        state.updateNormalTabs()
        let urls = ["https://pin.example", "https://two.example", "https://three.example"]

        XCTAssertTrue(state.moveNormalTabs(tabIds: [1, 2, 3], toPinnedTabs: 0))
        await settle()
        XCTAssertEqual(pinnedURLs, urls)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Pin Tabs")

        await perform(redo: false)
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        XCTAssertEqual(state.normalTabs.map(\.guid), [1, 2, 3])
        XCTAssertNil(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow))

        await perform(redo: true)
        XCTAssertEqual(pinnedURLs, urls)
    }
}
