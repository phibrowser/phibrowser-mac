// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

/// Custom icons of bookmarks and pinned tabs: one per page, and one for a
/// whole split.
@MainActor
final class BookmarkAndPinIconTests: XCTestCase {
    private let one = "emoji:one"
    private let two = "emoji:two"
    private let whole = "emoji:whole"
    private var core: CoreBackedStore!
    private var state: BrowserState!
    private var undoWindow: TestUndoWindow!

    private var manager: BookmarkManager { state.bookmarkManager }

    override func setUp() async throws {
        core = try await CoreBackedStore.make()
        state = BrowserState(windowId: -982642, localStore: core.store, profileId: LocalStore.defaultProfileId,
                             spaceId: LocalStore.defaultSpaceId)
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
        _ = manager
        await settle()
    }

    override func tearDown() async throws {
        OverlayToastCenter.shared.clearWindow(windowId: state.windowId)
        TestUndoWindow.uninstall()
        undoWindow = nil
        state = nil
        await core?.close()
        core = nil
    }

    private func settle() async {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
        await settle()
    }

    private func row(_ guid: String) -> BookmarkRecord? { core.bookmarks.record(id: guid) }

    private var pins: [PinRecord] { core.pinList().rows }

    @discardableResult
    private func addTab(_ guid: Int, url: String, customGuid: String? = nil) -> Tab {
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: url, title: nil)
        let tab = Tab(guid: guid, url: url, isActive: false, index: state.tabs.count,
                      webContentView: wrapper, customGuid: customGuid)
        state.tabs.append(tab)
        state.updateNormalTabs()
        return tab
    }

    private func addSplitBookmark(icons: BookmarkIcons = BookmarkIcons()) async throws -> String {
        let id = try await core.addBookmark(url: "https://left.example/", title: "Left",
                                            secondaryUrl: "https://right.example/", secondaryTitle: "Right",
                                            icons: icons)
        await settle()
        return id
    }

    /// A split bookmark of two pages, open as the split "live".
    private func addOpenSplitBookmark(icons: BookmarkIcons = BookmarkIcons()) async throws -> (Bookmark, Tab, Tab) {
        let id = try await addSplitBookmark(icons: icons)
        let left = addTab(30, url: "https://left.example/")
        let right = addTab(31, url: "https://right.example/")
        state.splitBookmarkBindings[id] = "live"
        state.handleSplitCreated(splitId: "live", tabIds: [30, 31], layout: .vertical, fractions: [0.5, 0.5])
        return (try XCTUnwrap(manager.bookmark(withGuid: id)), left, right)
    }

    /// A pinned split of two pages, open as the split "live".
    private func addOpenPinnedSplit() async throws -> (ids: [String], left: Tab, right: Tab) {
        let ids = try await core.addPin([PinContent(url: "https://left.example/", title: "Left"),
                                         PinContent(url: "https://right.example/", title: "Right")],
                                        layout: SplitLayout.vertical.rawValue)
        try await CoreBackedStore.waitUntil("the pinned split") { state.pinnedTabs.map(\.guidInLocalDB) == ids }
        let left = addTab(40, url: "https://left.example/", customGuid: ids[0])
        let right = addTab(41, url: "https://right.example/", customGuid: ids[1])
        left.isPinned = true
        right.isPinned = true
        state.splits = [SplitGroup(id: "live", tabIds: [40, 41], layout: .vertical,
                                   fractions: [0.5, 0.5], isPinned: true)]
        return (ids, left, right)
    }

    func testIconsWithoutAValueAtTheEndAreEqual() {
        XCTAssertEqual(BookmarkIcons(panes: [one, nil]), BookmarkIcons(panes: [one]))
        XCTAssertEqual(BookmarkIcons(panes: [nil, nil]), BookmarkIcons())
    }

    func testBookmarkIconIsSavedShownByItsOpenTabAndUndone() async throws {
        let id = try await core.addBookmark(url: "https://b.example/", title: "B")
        await settle()
        let live = addTab(20, url: "https://b.example/", customGuid: id)

        manager.updateIcons(guid: id, to: BookmarkIcons(panes: [one]))
        await settle()
        XCTAssertEqual(row(id)?.icons.pane(0), one)
        XCTAssertEqual(live.customIcon, one)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Change Icon")

        await perform(redo: false)
        XCTAssertEqual(row(id)?.icons, BookmarkIcons())
        XCTAssertNil(live.customIcon)
        await perform(redo: true)
        XCTAssertEqual(row(id)?.icons.pane(0), one)
        XCTAssertEqual(live.customIcon, one)
    }

    func testOpenSplitBookmarkShowsEverySavedIcon() async throws {
        let icons = BookmarkIcons(panes: [nil, two], split: whole)
        let (bookmark, left, right) = try await addOpenSplitBookmark(icons: icons)
        XCTAssertEqual(bookmark.icons, icons)
        XCTAssertNil(left.customIcon)
        XCTAssertEqual(right.customIcon, two)
        XCTAssertEqual(state.splits.first?.icon, whole)

        manager.updateIcons(guid: bookmark.guid, to: BookmarkIcons(panes: [one, two]))
        await settle()
        XCTAssertEqual(left.customIcon, one)
        XCTAssertNil(state.splits.first?.icon)
        XCTAssertEqual(row(bookmark.guid)?.icons, BookmarkIcons(panes: [one, two]))

        await perform(redo: false)
        XCTAssertEqual(row(bookmark.guid)?.icons, icons)
        XCTAssertEqual(state.splits.first?.icon, whole)
    }

    func testReversedSplitBookmarkKeepsEachIconWithItsPage() async throws {
        let (bookmark, left, right) = try await addOpenSplitBookmark(icons: BookmarkIcons(panes: [one, two], split: whole))

        state.handleSplitContentsChanged(splitId: "live", tabIds: [31, 30])
        await settle()

        let saved = try XCTUnwrap(row(bookmark.guid))
        XCTAssertEqual(saved.url, "https://right.example/")
        XCTAssertEqual(saved.icons, BookmarkIcons(panes: [two, one], split: whole))
        XCTAssertEqual(left.customIcon, one)
        XCTAssertEqual(right.customIcon, two)
    }

    func testDuplicatedAndRestoredBookmarksKeepTheirIcons() async throws {
        let icons = BookmarkIcons(panes: [one, two], split: whole)
        let id = try await addSplitBookmark(icons: icons)

        state.duplicateBookmark(guid: id)
        await settle()
        XCTAssertEqual(manager.rootFolder.children.map(\.icons), [icons, icons])

        manager.removeBookmark(try XCTUnwrap(manager.bookmark(withGuid: id)))
        await settle()
        XCTAssertEqual(manager.rootFolder.children.count, 1)
        await perform(redo: false)
        XCTAssertEqual(manager.rootFolder.children.map(\.icons), [icons, icons])
    }

    func testTabMovedIntoBookmarksKeepsItsIcon() async throws {
        let tab = addTab(1, url: "https://tab.example")
        tab.customIcon = one

        XCTAssertTrue(state.moveNormalTab(tabId: 1, toBookmark: nil, index: nil))
        await settle()

        XCTAssertEqual(manager.rootFolder.children.first?.icons, BookmarkIcons(panes: [one]))
        XCTAssertEqual(tab.customIcon, one)
    }

    func testPinnedSplitSavesAnIconForTheWholeAndForEachPage() async throws {
        let (ids, left, right) = try await addOpenPinnedSplit()

        state.setPinnedSplitIcon(dbGuids: ids, to: whole)
        state.setTabIcon(right, to: two)
        await settle()

        XCTAssertEqual(pins.map(\.splitIcon), [whole, whole])
        XCTAssertEqual(pins.map(\.icon), [nil, two])
        XCTAssertNil(left.customIcon)
        XCTAssertEqual(right.customIcon, two)
        XCTAssertEqual(state.splits.first?.icon, whole)

        await SpaceUndoCenter.shared.perform(redo: false, in: undoWindow)
        XCTAssertNil(right.customIcon)
        await SpaceUndoCenter.shared.perform(redo: false, in: undoWindow)
        XCTAssertNil(state.splits.first?.icon)
        XCTAssertNil(state.pinnedSplitIcon(dbGuids: ids))
    }

    func testPinnedSplitMovedIntoBookmarksKeepsItsIcons() async throws {
        let (ids, _, right) = try await addOpenPinnedSplit()
        state.setPinnedSplitIcon(dbGuids: ids, to: whole)
        state.setTabIcon(right, to: two)

        state.movePinnedTabOut(pinnedGuid: ids[0], toBookmark: nil, index: 0)
        await settle()

        XCTAssertEqual(manager.rootFolder.children.first?.icons, BookmarkIcons(panes: [nil, two], split: whole))
    }

    func testPinnedSplitTakesTheIconsOfTheSplitItCameFrom() async throws {
        addTab(1, url: "https://one.example/").customIcon = one
        addTab(2, url: "https://two.example/")
        state.handleSplitCreated(splitId: "live", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.setSplitIcon("live", to: whole)

        state.toggleSplitPinStatus("live")
        await settle()

        XCTAssertEqual(pins.map(\.icon), [one, nil])
        XCTAssertEqual(pins.map(\.splitIcon), [whole, whole])
        XCTAssertEqual(state.splits.first?.icon, whole)
    }

    @discardableResult
    private func arrive(_ guid: Int, url: String, customGuid: String? = nil) -> Tab {
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: url, title: nil)
        let tab = Tab(guid: guid, url: url, isActive: false, index: state.tabs.count,
                      webContentView: wrapper, customGuid: customGuid)
        state.handleNewTabFromChromium(tab)
        return tab
    }

    func testOpenedPinAndBookmarkGiveTheirTabsTheIconAtOnce() async throws {
        let pin = try await core.addPin([PinContent(url: "https://pin.example/", title: "Pin", icon: one)])
        let bookmark = try await core.addBookmark(url: "https://b.example/", title: "B",
                                                  icons: BookmarkIcons(panes: [two]))
        await settle()

        XCTAssertEqual(arrive(50, url: "https://pin.example/", customGuid: pin[0]).customIcon, one)
        XCTAssertEqual(arrive(51, url: "https://b.example/", customGuid: bookmark).customIcon, two)
    }

    func testClosedBookmarksMovedToTheTabListTogetherKeepTheirIconsAndOrder() async throws {
        addTab(1, url: "https://tab.example/")
        let ids = [try await core.addBookmark(url: "https://a.example/", title: "A", icons: BookmarkIcons(panes: [one])),
                   try await core.addBookmark(url: "https://b.example/", title: "B", icons: BookmarkIcons(panes: [two]))]
        await settle()
        for (index, id) in ids.enumerated() {
            state.moveBookmarkOut(try XCTUnwrap(manager.bookmark(withGuid: id)), toNormalTabs: index)
        }

        let first = arrive(2, url: "https://a.example/")
        let second = arrive(3, url: "https://b.example/")

        XCTAssertEqual([first.customIcon, second.customIcon], [one, two])
        XCTAssertEqual(state.normalTabs.map(\.guid), [2, 3, 1])
    }

    func testPageOpenedToReplaceAPaneBringsItsIconToTheSplitBookmark() async throws {
        _ = try await addOpenSplitBookmark()
        let marker = SplitPendingGuid.swapSlot.mint()
        state.pendingSplitSlotSwapByCustomGuid[marker] = PendingSplitSlotSwap(splitId: "live", slotIndex: 1, icon: one)

        XCTAssertEqual(arrive(60, url: "https://new.example/", customGuid: marker).customIcon, one)
    }

    func testRedoOfMovingABookmarkToPinnedTabsKeepsItsIcon() async throws {
        let id = try await core.addBookmark(url: "https://b.example/", title: "B", icons: BookmarkIcons(panes: [one]))
        await settle()
        state.moveBookmarkOut(try XCTUnwrap(manager.bookmark(withGuid: id)), toPinnedTabs: 0)
        await settle()
        XCTAssertEqual(pins.map(\.icon), [one])

        await perform(redo: false)
        XCTAssertTrue(pins.isEmpty)
        await perform(redo: true)
        XCTAssertEqual(pins.map(\.icon), [one])
    }

    func testReopenedSplitTakesItsIconOnceChromiumReportsIt() {
        addTab(1, url: "https://one.example")
        addTab(2, url: "https://two.example")
        state.pendingSplitIconByCreateId["new"] = whole

        state.handleSplitCreated(splitId: "new", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])

        XCTAssertEqual(state.splits.first?.icon, whole)
        XCTAssertTrue(state.pendingSplitIconByCreateId.isEmpty)
    }

    func testMenusOfferTheWholeSplitAndEachPage() {
        let single = NSMenu()
        Bookmark(title: "One", url: "https://one.example").makeContextMenu(on: single, source: .sidebar)
        XCTAssertTrue(single.items.contains { $0.title == "Change Icon…" })

        for source in [BookmarkMenuSource.sidebar, .bookmarkBar] {
            let split = NSMenu()
            Bookmark(title: "Left", url: "https://left.example", secondaryUrl: "https://right.example",
                     layout: .vertical).makeContextMenu(on: split, source: source)
            let submenu = split.items.first { $0.title == "Change Icon" }?.submenu
            XCTAssertEqual(submenu?.items.map(\.title), ["Whole Split…", "", "Left Page…", "Right Page…"])
        }
        XCTAssertEqual(SplitIconMenu.Target(tag: 0), .split)
        XCTAssertEqual(SplitIconMenu.Target(tag: 2), .pane(1))
    }
}
