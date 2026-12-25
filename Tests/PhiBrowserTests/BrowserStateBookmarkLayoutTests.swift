// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftData
import XCTest
@testable import Phi

@MainActor
final class BrowserStateBookmarkLayoutTests: XCTestCase {
    private var tempDirectories: [URL] = []
    private var originalLayoutRawValue: String?
    /// The hosted tests share the app's own preferences.
    private static let clearedKeys = [
        Tinker.Key.balancedBookmarkBar.rawValue, Tinker.Key.balancedAlwaysShowBookmarkBar.rawValue,
        "SidebarCollapsedBookmarkRootSpaceIds",
    ]
    private var originalValues: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalLayoutRawValue = UserDefaults.standard.string(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        for key in Self.clearedKeys {
            originalValues[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDownWithError() throws {
        CoreBackedStore.closeAllBlocking()
        if let originalLayoutRawValue {
            UserDefaults.standard.set(originalLayoutRawValue,
                                      forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        }
        for key in Self.clearedKeys {
            UserDefaults.standard.set(originalValues[key], forKey: key)
        }
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification,
                                        object: UserDefaults.standard)

        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        try super.tearDownWithError()
    }

    func testBookmarkEditSubmenuIsLimitedToOrdinarySidebarBookmarks() {
        let bookmark = Bookmark(title: "Bookmark", url: "https://example.com")
        let menu = NSMenu()
        bookmark.makeContextMenu(on: menu, source: .sidebar)
        let submenu = menu.items.compactMap(\.submenu).first {
            $0.items.contains { $0.action == NSSelectorFromString("replaceSavedBookmarkURL") }
        }
        XCTAssertEqual(submenu?.items.count, 2)
        XCTAssertEqual(submenu?.items.first?.action, NSSelectorFromString("edit"))
        XCTAssertEqual(submenu?.items.last?.isEnabled, false)
        submenu?.update()
        XCTAssertEqual(submenu?.items.last?.isEnabled, false)

        bookmark.makeContextMenu(on: menu, source: .bookmarkBar)
        XCTAssertTrue(menu.items.contains { $0.action == NSSelectorFromString("edit") })
        XCTAssertFalse(menu.items.contains { $0.submenu?.items.contains { $0.action == NSSelectorFromString("replaceSavedBookmarkURL") } == true })

        bookmark.secondaryUrl = "https://split.example"
        bookmark.makeContextMenu(on: menu, source: .sidebar)
        XCTAssertTrue(menu.items.contains { $0.action == NSSelectorFromString("edit") })
        XCTAssertFalse(menu.items.contains { $0.submenu?.items.contains { $0.action == NSSelectorFromString("replaceSavedBookmarkURL") } == true })
    }

    func testReplacementTitleMatchesDisplayedRootURL() throws {
        for (suffix, display) in [("/", "example.com"), ("/?q=50", "example.com/?q=50"),
                                  ("/#episode", "example.com/#episode"), ("/?", "example.com/?"),
                                  ("/#", "example.com/#")] {
            let url = try XCTUnwrap(URL(string: "https://www.example.com" + suffix))
            XCTAssertNil(SavedPageReplacement(url: url, title: display, savedTitle: "My bookmark").replacementTitle, display)
            XCTAssertEqual(SavedPageReplacement(url: url, title: "Episode 50", savedTitle: "My bookmark").replacementTitle, "Episode 50")
        }
    }

    func testReplaceSavedBookmarkPageUndoRedo() async throws {
        let state = try makeState()
        func waitForBookmark(_ condition: @escaping () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition())
        }
        // Seeded through the core (step T): the core gives the bookmark its ID.
        let guid = try CoreBackedStore.bookmark(in: state, url: "https://old.example", title: "Bookmark")
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: guid))
        let window = TestUndoWindow([state])
        TestUndoWindow.install([window])
        defer { TestUndoWindow.uninstall() }
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid))
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://old.example")
        let tab = Tab(guid: 101, url: wrapper.urlString, isActive: false, index: 0,
                      webContentView: wrapper, customGuid: bookmark.guid)
        state.tabs = [tab]
        bookmark.isOpened = true
        bookmark.chromiumTabGuid = tab.guid
        bookmark.setWebContentWrapper(wrapper)
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid))
        wrapper.title = "Episode 50"
        wrapper.urlString = "https://new.example/path"
        XCTAssertNotNil(state.replacementPageForBookmark(guid: bookmark.guid))
        await state.replaceSavedURLForBookmark(guid: bookmark.guid)
        try await waitForBookmark { bookmark.url == "https://new.example/path" }
        XCTAssertEqual(bookmark.title, "Bookmark")
        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.customValues.isEmpty)
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid))
        wrapper.urlString = "https://another.example/path"
        wrapper.title = "  "
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid)?.replacementTitle)
        wrapper.title = bookmark.title
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid)?.replacementTitle)
        for title in ["https://another.example/path", "another.example/path"] {
            wrapper.title = title
            XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid)?.replacementTitle)
            await state.replaceSavedURLForBookmark(guid: bookmark.guid, includingTitle: true)
            XCTAssertEqual(window.undoHistory.undoStack.count, 1)
        }
        wrapper.title = "Episode 51"
        XCTAssertEqual(state.replacementPageForBookmark(guid: bookmark.guid)?.replacementTitle, "Episode 51")
        await state.replaceSavedURLForBookmark(guid: bookmark.guid, includingTitle: true)
        try await waitForBookmark { bookmark.url == wrapper.urlString && bookmark.title == "Episode 51" }
        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        XCTAssertEqual(window.undoHistory.undoStack.count, 2)
        for (redo, url, title) in [(false, "https://new.example/path", "Bookmark"),
                                   (false, "https://old.example", "Bookmark"),
                                   (true, "https://new.example/path", "Bookmark"),
                                   (true, "https://another.example/path", "Episode 51")] {
            let outcome = await SpaceUndoCenter.shared.perform(redo: redo, in: window)
            XCTAssertEqual(outcome, .applied)
            try await waitForBookmark { bookmark.url == url && bookmark.title == title }
        }
        XCTAssertTrue(wrapper.inPlaceNavigatedURLs.isEmpty)
        XCTAssertTrue(wrapper.navigatedURLs.isEmpty)
        wrapper.urlString = "https://another.example"
        bookmark.secondaryUrl = "https://split.example"
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid))
        bookmark.secondaryUrl = nil
        state.tabs = []
        XCTAssertNil(state.replacementPageForBookmark(guid: bookmark.guid))
    }

    func testMiddleClickClosesSidebarBookmarkAndKeepsSavedEntry() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state, guid: "middle-click", url: "https://example.com")
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: bookmark.url)
        let tab = Tab(guid: 101, url: bookmark.url, isActive: false, index: 0,
                      webContentView: wrapper, customGuid: bookmark.guid)
        state.tabs = [tab]
        state.handleBookmarkTabOpened(tab)

        let controller = SidebarTabListViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        controller.setActive(true)
        defer { controller.setActive(false) }
        controller.view.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(controller.view.subviews.compactMap {
            ($0 as? NSScrollView)?.documentView as? SideBarOutlineView
        }.first)
        let row = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? Bookmark)?.guid == bookmark.guid
        })
        controller.outlineView(outline, didMiddleClickRow: row, at: .zero)
        XCTAssertEqual(wrapper.closeCount, 1)
        XCTAssertNotNil(state.bookmarkManager.bookmark(withGuid: bookmark.guid))
        bookmark.isOpened = false
        controller.outlineView(outline, didMiddleClickRow: row, at: .zero)
        XCTAssertEqual(wrapper.closeCount, 1)
    }

    /// PHI-2538: a click sent straight to the window leaves an unrelated current
    /// event in place, and reading `clickCount` from a non-mouse event throws.
    func testBookmarkClicksIgnoreAnUnrelatedCurrentEvent() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state, guid: "forwarded-click", url: "https://example.com")
        let tab = Tab(guid: 101, url: bookmark.url, isActive: false, index: 0,
                      webContentView: BookmarkLayoutTestWebContentWrapper(urlString: bookmark.url),
                      customGuid: bookmark.guid)
        state.tabs = [tab]
        state.handleBookmarkTabOpened(tab)

        let controller = SidebarTabListViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        let window = NSWindow(contentRect: controller.view.frame, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(controller.view)
        controller.setActive(true)
        defer { controller.setActive(false); window.close() }
        controller.view.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(controller.view.subviews.compactMap {
            ($0 as? NSScrollView)?.documentView as? SideBarOutlineView
        }.first)

        func click(count: Int) throws {
            let row = try XCTUnwrap((0..<outline.numberOfRows).first {
                (outline.item(atRow: $0) as? Bookmark)?.guid == bookmark.guid
            })
            let rect = outline.rect(ofRow: row)
            let point = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: count, pressure: 1))
            }
            let unrelated = try XCTUnwrap(NSEvent.otherEvent(
                with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0))
            NSApp.postEvent(unrelated, atStart: true)
            _ = NSApp.nextEvent(matching: .applicationDefined, until: .distantPast, inMode: .default, dequeue: true)
            XCTAssertEqual(NSApp.currentEvent?.type, .applicationDefined)
            // The outline's tracking loop consumes the queued mouseUp.
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            outline.mouseDown(with: try event(.leftMouseDown))
        }

        try click(count: 1)
        XCTAssertTrue(waitUntil { state.focusingTab?.guid == tab.guid })
        XCTAssertFalse(bookmark.isEditing)

        try click(count: 2)
        XCTAssertTrue(waitUntil { bookmark.isEditing })
    }

    func testTabTracksWebContentUnloadedState() {
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://example.com")
        wrapper.isUnloaded = true
        let tab = Tab(
            guid: 100,
            url: wrapper.urlString,
            isActive: false,
            index: 0,
            webContentView: wrapper
        )

        XCTAssertTrue(tab.isUnloaded)

        wrapper.isUnloaded = false

        XCTAssertTrue(waitUntil { !tab.isUnloaded })
    }

    func testSidebarSplitPairKeepsFaviconsOpaqueAcrossReclaimedStatesAndPreferenceChanges() {
        let defaults = UserDefaults.standard
        let key = PhiPreferences.GeneralSettings.showUnloadedTabIndicators.rawValue
        let originalValue = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        defer {
            defaults.set(originalValue, forKey: key)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        }

        let leftWrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://left.example")
        leftWrapper.isUnloaded = true
        let rightWrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://right.example")
        let leftTab = Tab(
            guid: 1,
            url: leftWrapper.urlString,
            isActive: false,
            index: 0,
            webContentView: leftWrapper
        )
        let rightTab = Tab(
            guid: 2,
            url: rightWrapper.urlString,
            isActive: false,
            index: 1,
            webContentView: rightWrapper
        )
        let cell = SidebarSplitCellView()
        cell.configure(with: SplitSidebarItem(
            groupId: "split-1-2",
            panes: [leftTab, rightTab],
            browserState: nil
        ))

        XCTAssertEqual(cell.faviconOpacity(paneIndex: 0), 1)
        XCTAssertEqual(cell.faviconOpacity(paneIndex: 1), 1)

        defaults.set(false, forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        XCTAssertTrue(waitUntil {
            cell.faviconOpacity(paneIndex: 0) == 1 && cell.faviconOpacity(paneIndex: 1) == 1
        })

        leftWrapper.isUnloaded = false
        rightWrapper.isDiscarded = true
        XCTAssertTrue(waitUntil { !leftTab.isUnloaded && rightTab.isDiscarded })
        XCTAssertEqual(cell.faviconOpacity(paneIndex: 0), 1)
        XCTAssertEqual(cell.faviconOpacity(paneIndex: 1), 1)

        defaults.set(true, forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        XCTAssertTrue(waitUntil {
            cell.faviconOpacity(paneIndex: 0) == 1 &&
                cell.faviconOpacity(paneIndex: 1) == 1
        })

        cell.prepareForReuse()
        XCTAssertEqual(cell.faviconOpacity(paneIndex: 0), 1)
        XCTAssertEqual(cell.faviconOpacity(paneIndex: 1), 1)
    }

    func testSwitchingToComfortableDetachesOpenBookmarkTab() throws {
        let state = try makeState()
        let bookmarkGuid = "bookmark-comfortable"
        let bookmark = try createBookmark(in: state,
                                          guid: bookmarkGuid,
                                          url: "https://bookmark.example")
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://bookmark.example")
        let bookmarkTab = Tab(guid: 101,
                              url: "https://bookmark.example",
                              isActive: true,
                              index: 0,
                              title: "Bookmark",
                              webContentView: wrapper,
                              customGuid: bookmarkGuid)
        state.tabs = [bookmarkTab]
        bookmark.isOpened = true
        bookmark.isActive = true
        bookmark.chromiumTabGuid = bookmarkTab.guid
        bookmark.setWebContentWrapper(wrapper)
        state.updateNormalTabs()

        XCTAssertEqual(bookmarkTab.guidInLocalDB, bookmarkGuid)
        XCTAssertTrue(state.normalTabs.isEmpty)

        switchLayout(to: .comfortable)
        XCTAssertTrue(waitUntil {
            state.layoutMode == .comfortable && bookmarkTab.guidInLocalDB == nil
        })

        XCTAssertEqual(wrapper.customValues.last, "")
        XCTAssertFalse(bookmark.isOpened)
        XCTAssertFalse(bookmark.isActive)
        XCTAssertEqual(bookmark.chromiumTabGuid, -1)
        XCTAssertEqual(state.normalTabs.map(\.guid), [101])
    }

    func testBalancedBookmarkBarTurnsAnOpenBookmarkIntoAnOrdinaryTab() throws {
        switchLayout(to: .balanced)
        let state = try makeState()
        let bookmark = try createBookmark(in: state, guid: "bookmark-bar", url: "https://bookmark.example")
        let tab = Tab(guid: 101, url: bookmark.url, isActive: true, index: 0,
                      webContentView: BookmarkLayoutTestWebContentWrapper(urlString: bookmark.url),
                      customGuid: bookmark.guid)
        state.tabs = [tab]
        state.handleBookmarkTabOpened(tab)
        state.updateNormalTabs()
        XCTAssertTrue(state.normalTabs.isEmpty)
        XCTAssertTrue(state.addressBarNavigationOpensNewTab(for: tab))

        Tinker.set(true, for: .balancedBookmarkBar)
        XCTAssertTrue(waitUntil { state.normalTabs.map(\.guid) == [101] })
        XCTAssertNil(tab.guidInLocalDB)
        XCTAssertFalse(bookmark.isOpened)
        XCTAssertFalse(state.addressBarNavigationOpensNewTab(for: tab))
        XCTAssertTrue(state.ordinaryTabCloseCandidates.contains { $0 === tab })

        // A tab dropped on the bar keeps its row.
        state.moveNormalTab(tabId: tab.guid, toBookmark: nil, index: nil)
        XCTAssertTrue(waitUntil { state.bookmarkManager.getAllBookmarks().count == 2 })
        XCTAssertEqual(state.normalTabs.map(\.guid), [101])
        XCTAssertFalse(state.addressBarNavigationOpensNewTab(for: tab))
    }

    func testBookmarkBarOnlyReplacesTheSidebarListInBalanced() {
        Tinker.set(true, for: .balancedBookmarkBar)
        XCTAssertEqual(LayoutMode.allCases.filter(\.showsBookmarksInBar), [.balanced, .comfortable])
        Tinker.set(nil, for: .balancedBookmarkBar)
        XCTAssertEqual(LayoutMode.allCases.filter(\.showsBookmarksInBar), [.comfortable])
    }

    func testViewMenuControlsBalancedsBookmarkBarOnItsOwn() throws {
        let comfortableKey = PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.rawValue
        let originalComfortable = UserDefaults.standard.object(forKey: comfortableKey)
        defer { UserDefaults.standard.set(originalComfortable, forKey: comfortableKey) }
        UserDefaults.standard.set(false, forKey: comfortableKey)
        let app = try XCTUnwrap(AppController.shared)
        let always = NSMenuItem(title: "", action: #selector(AppController.toggleBookmarkBar(_:)), keyEquivalent: "")
        let onNewTab = NSMenuItem(title: "", action: #selector(AppController.toggleBookmarkBarOnNewTab(_:)), keyEquivalent: "")

        switchLayout(to: .balanced)
        XCTAssertFalse(app.validateUserInterfaceItem(always))
        XCTAssertTrue(always.isHidden)

        Tinker.set(true, for: .balancedBookmarkBar)
        XCTAssertTrue(app.validateUserInterfaceItem(always))
        XCTAssertFalse(always.isHidden)
        XCTAssertEqual(always.state, .on)
        XCTAssertFalse(app.validateUserInterfaceItem(onNewTab), "Always Show already covers new tabs")

        app.toggleBookmarkBar(nil)
        XCTAssertTrue(app.validateUserInterfaceItem(always))
        XCTAssertEqual(always.state, .off)
        XCTAssertTrue(app.validateUserInterfaceItem(onNewTab))
        XCTAssertFalse(onNewTab.isHidden)

        app.toggleBookmarkBar(nil)
        XCTAssertFalse(PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.loadValue())

        app.toggleBookmarkBar(nil)
        Tinker.set(nil, for: .balancedBookmarkBar)
        Tinker.set(true, for: .balancedBookmarkBar)
        XCTAssertTrue(LayoutMode.balanced.alwaysShowsBookmarkBar, "Turning the bar on again starts with it shown")
    }

    func testSidebarDropsItsBookmarksWhileTheBarShowsThem() throws {
        switchLayout(to: .balanced)
        let state = try makeState()
        _ = try createBookmark(in: state, guid: "sidebar-row", url: "https://bookmark.example")
        let controller = SidebarTabListViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        controller.setActive(true)
        defer { controller.setActive(false) }
        controller.view.layoutSubtreeIfNeeded()
        let outline = try XCTUnwrap(controller.view.subviews.compactMap {
            ($0 as? NSScrollView)?.documentView as? SideBarOutlineView
        }.first)
        func listsBookmarks() -> Bool {
            (0..<outline.numberOfRows).contains {
                outline.item(atRow: $0) is Bookmark || outline.item(atRow: $0) is SpaceRootSidebarItem
            }
        }
        XCTAssertTrue(waitUntil { listsBookmarks() })

        Tinker.set(true, for: .balancedBookmarkBar)
        XCTAssertTrue(waitUntil { !listsBookmarks() })
        XCTAssertTrue(state.visibleBookmarkTabs.isEmpty)

        Tinker.set(nil, for: .balancedBookmarkBar)
        XCTAssertTrue(waitUntil { listsBookmarks() })

        Tinker.set(true, for: .balancedBookmarkBar)
        XCTAssertTrue(waitUntil { !listsBookmarks() })
        switchLayout(to: .performance)
        XCTAssertTrue(waitUntil { listsBookmarks() })
    }

    func testSwitchingToComfortableDetachesSplitBookmarkBindingWithoutRemovingSplit() throws {
        let state = try makeState()
        let bookmarkGuid = "split-bookmark-comfortable"
        let bookmark = try createBookmark(in: state,
                                          guid: bookmarkGuid,
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")
        let primary = Tab(guid: 201,
                          url: "https://primary.example",
                          isActive: true,
                          index: 0,
                          title: "Primary")
        let secondary = Tab(guid: 202,
                            url: "https://secondary.example",
                            isActive: false,
                            index: 1,
                            title: "Secondary")
        let split = SplitGroup(id: "split-comfortable",
                               tabIds: [primary.guid, secondary.guid],
                               layout: .vertical,
                               fractions: [0.5, 0.5])
        state.tabs = [primary, secondary]
        state.splits = [split]
        state.splitBookmarkBindings[bookmarkGuid] = split.id
        state.syncSplitBookmarkOpenedState(bookmarkGuid: bookmarkGuid)
        state.updateNormalTabs()

        XCTAssertTrue(bookmark.isOpened)
        XCTAssertTrue(state.normalTabs.isEmpty)

        switchLayout(to: .comfortable)
        XCTAssertTrue(waitUntil {
            state.layoutMode == .comfortable && state.splitBookmarkBindings[bookmarkGuid] == nil
        })

        XCTAssertEqual(state.splits, [split])
        XCTAssertFalse(bookmark.isOpened)
        XCTAssertEqual(bookmark.chromiumTabGuid, -1)
        XCTAssertEqual(state.normalTabs.map(\.guid), [201, 202])
    }

    func testOpeningSplitBookmarkInComfortableDoesNotBindPendingSplitToBookmark() throws {
        let state = try makeState()
        let bookmarkGuid = "split-bookmark-open-comfortable"
        let bookmark = try createBookmark(in: state,
                                          guid: bookmarkGuid,
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")
        state.layoutMode = .comfortable

        state.openBookmark(bookmark)

        XCTAssertEqual(state.pendingPrimarySplitTargetByGuid.count, 1)
        XCTAssertNil(state.pendingPrimarySplitTargetByGuid.values.first?.boundBookmarkGuid)
    }

    func testOpeningSplitBookmarkRestoresPersistedLayout() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state,
                                          guid: "stacked-bookmark",
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example",
                                          layout: .horizontal)

        XCTAssertEqual(bookmark.layout, .horizontal)

        state.openBookmark(bookmark)

        XCTAssertEqual(state.pendingPrimarySplitTargetByGuid.values.first?.layout, .horizontal)
    }

    func testLegacySplitBookmarkDefaultsToSideBySideLayout() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state,
                                          guid: "legacy-split-bookmark",
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")

        XCTAssertEqual(bookmark.layout, .vertical)
    }

    func testChangingSplitBookmarkLayoutUpdatesRuntimeAndStore() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state,
                                          guid: "convert-split-bookmark",
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")

        state.updateBookmarkSplitLayout(bookmarkGuid: bookmark.guid, layout: .horizontal)

        XCTAssertEqual(bookmark.layout, .horizontal)
        // The store's row, read through the core's facade (step T).
        XCTAssertTrue(waitUntil {
            state.localStore.bookmarkStore.record(id: bookmark.guid)?.layout == SplitLayout.horizontal.rawValue
        })
    }

    /// PHI-2046 (b): a divider drag in a split opened from a bookmark reports
    /// the unchanged orientation; it must not write it over the orientation
    /// sync landed for the bookmark.
    func testADividerDragDoesNotWriteTheOrientationOverTheBookmark() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state,
                                          guid: "landed-layout-bookmark",
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example",
                                          layout: .horizontal)
        state.splits = [SplitGroup(id: "split-bound", tabIds: [910, 911], layout: .vertical,
                                   fractions: [0.5, 0.5])]
        state.splitBookmarkBindings[bookmark.guid] = "split-bound"

        state.handleSplitVisualsChanged(splitId: "split-bound", layout: .vertical, fractions: [0.3, 0.7])

        XCTAssertEqual(bookmark.layout, .horizontal)
        XCTAssertEqual(state.splits.first?.fractions, [0.3, 0.7])
    }

    func testSwitchingToComfortableClearsPrimaryPendingSplitBookmarkBinding() throws {
        let state = try makeState()
        let bookmarkGuid = "split-bookmark-primary-pending"
        let bookmark = try createBookmark(in: state,
                                          guid: bookmarkGuid,
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")

        state.openBookmark(bookmark)

        let pendingGuid = try XCTUnwrap(
            state.pendingPrimarySplitTargetByGuid.first {
                $0.value.boundBookmarkGuid == bookmarkGuid
            }?.key
        )

        switchLayout(to: .comfortable)
        XCTAssertTrue(waitUntil {
            state.pendingPrimarySplitTargetByGuid[pendingGuid]?.boundBookmarkGuid == nil
        })

        let primaryTab = Tab(guid: 301,
                             url: "https://primary.example",
                             isActive: true,
                             index: 0,
                             title: "Primary",
                             customGuid: pendingGuid)
        state.consumePendingPrimarySplit(for: primaryTab)

        XCTAssertTrue(state.pendingSplitPartnerByCustomGuid.values.allSatisfy {
            $0.boundBookmarkGuid == nil
        })
    }

    func testSwitchingToComfortableClearsPartnerPendingSplitBookmarkBinding() throws {
        let state = try makeState()
        let bookmarkGuid = "split-bookmark-partner-pending"
        let bookmark = try createBookmark(in: state,
                                          guid: bookmarkGuid,
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")
        state.openBookmark(bookmark)
        let pendingGuid = try XCTUnwrap(
            state.pendingPrimarySplitTargetByGuid.first {
                $0.value.boundBookmarkGuid == bookmarkGuid
            }?.key
        )
        let primaryTab = Tab(guid: 401,
                             url: "https://primary.example",
                             isActive: true,
                             index: 0,
                             title: "Primary",
                             customGuid: pendingGuid)
        state.consumePendingPrimarySplit(for: primaryTab)
        let partnerPendingGuid = try XCTUnwrap(
            state.pendingSplitPartnerByCustomGuid.first {
                $0.value.boundBookmarkGuid == bookmarkGuid
            }?.key
        )

        switchLayout(to: .comfortable)
        XCTAssertTrue(waitUntil {
            state.pendingSplitPartnerByCustomGuid[partnerPendingGuid]?.boundBookmarkGuid == nil
        })
    }

    /// The primary pane of a split bookmark, arrived from Chromium while its
    /// split is still opening.
    private func arrivePrimaryPane(of bookmark: Bookmark, in state: BrowserState, tabId: Int) throws {
        state.openBookmark(bookmark)
        let pendingGuid = try XCTUnwrap(
            state.pendingPrimarySplitTargetByGuid.first {
                $0.value.boundBookmarkGuid == bookmark.guid
            }?.key
        )
        state.handleNewTabFromChromium(Tab(guid: tabId,
                                           url: "https://primary.example",
                                           isActive: true,
                                           index: 0,
                                           title: "Primary",
                                           customGuid: pendingGuid))
    }

    /// Chromium reports a split a moment after its panes arrive. The panes
    /// of a split its bookmark opened stay out of the tab list meanwhile,
    /// instead of each flashing a row that vanishes behind the bookmark.
    func testPanesOfASplitOpeningFromItsBookmarkStayOutOfTheTabList() throws {
        let state = try makeState()
        let bookmarkGuid = "split-bookmark-opening"
        let bookmark = try createBookmark(in: state,
                                          guid: bookmarkGuid,
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")

        try arrivePrimaryPane(of: bookmark, in: state, tabId: 501)

        XCTAssertEqual(state.splitPaneIdsOpeningBehindBookmark, [501])
        XCTAssertTrue(state.normalTabs.isEmpty)

        // The partner is tracked the same way on arrival; then the split lands.
        state.tabs.append(Tab(guid: 502, url: "https://secondary.example",
                              isActive: false, index: 1, title: "Secondary"))
        state.splitPaneIdsOpeningBehindBookmark.insert(502)
        state.splitBookmarkBindings[bookmarkGuid] = "split"
        state.handleSplitCreated(splitId: "split", tabIds: [501, 502],
                                 layout: .vertical, fractions: [0.5, 0.5])

        XCTAssertTrue(state.splitPaneIdsOpeningBehindBookmark.isEmpty)
        XCTAssertTrue(state.normalTabs.isEmpty, "The bound split keeps its panes behind the bookmark")
    }

    func testPaneOfABookmarkSplitThatNeverFormsIsListed() throws {
        let state = try makeState()
        let bookmark = try createBookmark(in: state,
                                          guid: "split-bookmark-abandoned",
                                          url: "https://primary.example",
                                          secondaryUrl: "https://secondary.example")
        try arrivePrimaryPane(of: bookmark, in: state, tabId: 601)
        XCTAssertTrue(state.normalTabs.isEmpty)

        state.listPanesNoLongerOpeningBehindBookmark([601])

        XCTAssertTrue(state.splitPaneIdsOpeningBehindBookmark.isEmpty)
        XCTAssertEqual(state.normalTabs.map(\.guid), [601])
    }

    /// A four-pane bookmark C, A, F, D bound to the live split of tabs 1...4.
    private func makeBoundFourPaneBookmark(in state: BrowserState, guid: String) throws -> Bookmark {
        // Seeded through the core (step T); `guid` names the case, the core
        // gives the bookmark its ID.
        let id = try CoreBackedStore.bookmark(in: state, url: "https://c.example/", title: "C",
                                              secondaryUrl: "https://a.example/", secondaryTitle: "A",
                                              extraPanes: [
                                                  SplitBookmarkExtraPane(url: "https://f.example/", title: "F"),
                                                  SplitBookmarkExtraPane(url: "https://d.example/", title: "D"),
                                              ])
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: id))
        state.tabs = (1...5).map { Tab(guid: $0, url: "https://e\($0).example/", isActive: false, index: $0, title: "E\($0)") }
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2, 3, 4], layout: .vertical,
                                 fractions: [0.25, 0.25, 0.25, 0.25])
        state.splitBookmarkBindings[id] = "split"
        state.updateNormalTabs()
        return bookmark
    }

    /// A third pane of a split bookmark is focused when it arrives, before
    /// Chromium adds it to the split. Once it joins, the bookmark row is
    /// active again even though focus does not move.
    func testBookmarkStaysActiveWhenTheFocusedPaneJoinsItsSplit() throws {
        let state = try makeState()
        let guid = try CoreBackedStore.bookmark(in: state, url: "https://a.example/", title: "A",
                                                secondaryUrl: "https://b.example/", secondaryTitle: "B",
                                                extraPanes: [SplitBookmarkExtraPane(url: "https://c.example/", title: "C")])
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: guid))
        let panes = (1...3).map { Tab(guid: $0, url: "https://p\($0).example/", isActive: false, index: $0, title: "P\($0)") }
        state.tabs = panes
        state.splitBookmarkBindings[guid] = "split"
        state.focuseTab(panes[0])
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        XCTAssertTrue(bookmark.isActive)

        // The third pane arrives focused, ahead of its join.
        state.focuseTab(panes[2])
        XCTAssertFalse(bookmark.isActive)

        state.handleSplitContentsChanged(splitId: "split", tabIds: [1, 2, 3])

        XCTAssertTrue(bookmark.isActive)
    }

    func testReorderingABoundSplitResequencesTheBookmarkPanes() throws {
        let state = try makeState()
        let bookmark = try makeBoundFourPaneBookmark(in: state, guid: "reorder-bookmark")

        state.handleSplitContentsChanged(splitId: "split", tabIds: [3, 1, 2, 4])

        XCTAssertEqual(bookmark.splitPanes.map(\.url),
                       ["https://f.example/", "https://c.example/", "https://a.example/", "https://d.example/"])
        XCTAssertEqual(bookmark.splitPanes.map(\.title), ["F", "C", "A", "D"])
        XCTAssertEqual(state.splitBookmarkBindings[bookmark.guid], "split")
        // The store's row, read through the core's facade (step T).
        XCTAssertTrue(waitUntil {
            state.localStore.bookmarkStore.record(id: bookmark.guid)?.url == "https://f.example/"
        })
        let row = try XCTUnwrap(state.localStore.bookmarkStore.record(id: bookmark.guid))
        XCTAssertEqual(row.secondaryUrl, "https://c.example/")
        XCTAssertEqual(row.extraPanes,
                       [SplitBookmarkExtraPane(url: "https://a.example/", title: "A"),
                        SplitBookmarkExtraPane(url: "https://d.example/", title: "D")])
    }

    /// Panes also leave one by one while the split, the window or the app
    /// closes; that must not strip the bookmark.
    func testPaneLeavingKeepsTheBoundBookmark() throws {
        let state = try makeState()
        let bookmark = try makeBoundFourPaneBookmark(in: state, guid: "teardown-bookmark")

        state.handleSplitContentsChanged(splitId: "split", tabIds: [2, 3, 4])
        state.handleSplitContentsChanged(splitId: "split", tabIds: [3, 4])

        XCTAssertEqual(bookmark.splitPanes.map(\.url),
                       ["https://c.example/", "https://a.example/", "https://f.example/", "https://d.example/"])
    }

    /// A page with an unload handler closes a moment after the other panes,
    /// once the split has dissolved and the bookmark has let go of it. It
    /// stays out of the tab list instead of flashing a row that vanishes.
    func testPaneClosingLastOutOfABookmarkSplitStaysOutOfTheTabList() throws {
        let state = try makeState()
        let bookmark = try makeBoundFourPaneBookmark(in: state, guid: "closing-bookmark")
        XCTAssertEqual(state.normalTabs.map(\.guid), [5])

        state.closeBookmark(bookmark)
        XCTAssertEqual(state.splitPaneIdsClosingBehindBookmark, [1, 2, 3, 4])

        // Panes 2...4 go right away; pane 1 is still running its handler.
        state.applyTabsRemoved([2, 3, 4])
        state.handleSplitRemoved(splitId: "split")
        XCTAssertNil(state.splitBookmarkBindings["closing-bookmark"])
        XCTAssertEqual(state.normalTabs.map(\.guid), [5])

        state.closeTab(1)
        XCTAssertTrue(state.splitPaneIdsClosingBehindBookmark.isEmpty)
        XCTAssertEqual(state.normalTabs.map(\.guid), [5])
    }

    /// A pane whose page held the close back stays open, as a normal tab.
    func testPaneOfAClosingBookmarkSplitThatStaysOpenIsListed() throws {
        let state = try makeState()
        let bookmark = try makeBoundFourPaneBookmark(in: state, guid: "held-back-bookmark")

        state.closeBookmark(bookmark)
        state.applyTabsRemoved([2, 3, 4])
        state.handleSplitRemoved(splitId: "split")
        XCTAssertEqual(state.normalTabs.map(\.guid), [5])

        state.listPanesNoLongerClosingBehindBookmark([1, 2, 3, 4])

        XCTAssertTrue(state.splitPaneIdsClosingBehindBookmark.isEmpty)
        XCTAssertEqual(Set(state.normalTabs.map(\.guid)), [1, 5])
    }

    func testReplacedPaneIsSavedIntoTheBoundBookmark() throws {
        let state = try makeState()
        let bookmark = try makeBoundFourPaneBookmark(in: state, guid: "replace-bookmark-pane")

        state.handleSplitContentsChanged(splitId: "split", tabIds: [1, 5, 3, 4])

        XCTAssertEqual(bookmark.splitPanes.map(\.url),
                       ["https://c.example/", "https://e5.example/", "https://f.example/", "https://d.example/"])
        XCTAssertEqual(bookmark.splitPanes.map(\.title), ["C", "E5", "F", "D"])
    }

    private func makeState() throws -> BrowserState {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let store = try CoreBackedStore.makeBlocking().store
        return BrowserState(windowId: 7, localStore: store, profileId: "Default")
    }

    private func createBookmark(in state: BrowserState,
                                guid: String,
                                url: String,
                                secondaryUrl: String? = nil,
                                layout: SplitLayout? = nil) throws -> Bookmark {
        // Seeded through the core (step T); `guid` names the case, the core
        // gives the bookmark its ID.
        let id = try CoreBackedStore.bookmark(in: state, url: url, secondaryUrl: secondaryUrl,
                                              layout: layout?.rawValue)
        return try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: id))
    }

    private func switchLayout(to mode: LayoutMode) {
        PhiPreferences.GeneralSettings.saveLayoutMode(mode)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification,
                                        object: UserDefaults.standard)
    }

    private func waitUntil(timeout: TimeInterval = 1,
                           condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return false
    }
}

final class BookmarkLayoutTestWebContentWrapper: NSObject, WebContentWrapper {
    let mediaControls: PhiMediaControls = InactiveMediaControlsStub()
    @objc dynamic weak var nativeView: NSView?
    @objc dynamic var isLoading = false
    @objc dynamic var loadingState = PhiTabLoadingState(rawValue: 0)!
    @objc dynamic var isFocused = false
    @objc dynamic var loadProgress: CGFloat = 1
    @objc dynamic var favIconURL: String?
    @objc dynamic var favIconData: Data?
    @objc dynamic var favIconRevision = 0
    @objc dynamic var canGoBack = false
    @objc dynamic var canGoForward = false
    @objc dynamic var title: String?
    @objc dynamic var urlString: String?
    @objc dynamic var securityInfo: [String: Any]?
    @objc dynamic var isCurrentlyAudible = false
    @objc dynamic var isAudioMuted = false
    @objc dynamic var isCapturingAudio = false
    @objc dynamic var isCapturingVideo = false
    @objc dynamic var isCapturingWindow = false
    @objc dynamic var isCapturingDisplay = false
    @objc dynamic var isCapturingTab = false
    @objc dynamic var isBeingMirrored = false
    @objc dynamic var isSharingScreen = false
    @objc dynamic var isInContentFullscreen = false
    @objc dynamic var isDiscarded = false
    @objc dynamic var isUnloaded = false
    @objc dynamic var isDistillable = false
    @objc dynamic var pageColor: NSColor?
    @objc dynamic var devToolsTargetId: String? = nil

    func checkPageLacksDarkAppearance(completion: @escaping (Bool) -> Void) {
        completion(false)
    }

    func checkPageIsDarkened(completion: @escaping (Bool) -> Void) {
        completion(false)
    }

    func requestAccessibilityTreeSnapshot(
        withMinimumPages minimumPages: Int,
        timeoutMs: Int,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        completion(nil)
    }

    private(set) var customValues: [String] = []

    init(urlString: String?) {
        self.urlString = urlString
        super.init()
    }

    private(set) var closeCount = 0
    func close() { closeCount += 1 }
    func reload() {}
    func reloadBypassingCache() {}
    func goBack() {}
    func goForward() {}
    func goBackInNewTab(foreground: Bool) {}
    func goForwardInNewTab(foreground: Bool) {}
    func reloadClearingCache() {}
    var isDevToolsOpen: Bool { false }
    func navigationHistoryEntries(forward: Bool) -> [any PhiNavigationHistoryEntry] { [] }
    func goToNavigationHistoryEntry(uniqueId: Int) {}
    func goToNavigationHistoryEntryInNewTab(uniqueId: Int, foreground: Bool) {}
    func stopLoading() {}
    private(set) var navigatedURLs: [String] = []
    func navigate(toURL urlString: String) {
        navigatedURLs.append(urlString)
        self.urlString = urlString
    }
    private(set) var inPlaceNavigatedURLs: [String] = []
    func navigateInPlace(toURL urlString: String) {
        inPlaceNavigatedURLs.append(urlString)
        self.urlString = urlString
    }
    func setAsActiveTab() {}
    func moveSelf(to newIndex: Int, selectAfterMove: Bool) {}
    func moveSelf(toNewWindow activateNewWindow: Bool) {}
    func moveSelf(toWindow targetWindowId: Int64, at insertIndex: Int) {}
    func moveSelf(toWindow targetWindowId: Int64,
                  andAddToGroupTokenHex targetGroupTokenHex: String,
                  beforeTabId anchorTabId: Int64) {}
    func moveSelf(toWindow targetWindowId: Int64,
                  andAddToGroupTokenHex targetGroupTokenHex: String,
                  afterTabId anchorTabId: Int64) {}
    func moveSplit(toNewWindow activateNewWindow: Bool) {}
    func moveSplit(toWindow targetWindowId: Int64, at insertIndex: Int) {}
    func updateTabCustomTitle(_ title: String) {}
    func updateTabCustomIcon(_ icon: String) {}
    func updateTabCustomValue(_ customValue: String) { customValues.append(customValue) }
    func focus() {}
    func restoreFocus() {}
    func updateSecurityState(_ securityState: [AnyHashable: Any]) {}
    func updateIsPeekSurface(_ isPeekSurface: Bool) {}
    func updateIsPeekPresented(_ presented: Bool) {}
    func toggleAudioMuted() {}
    func setAudioMuted(_ muted: Bool) {}
    func muteAudio() {}
    func unmuteAudio() {}
}
