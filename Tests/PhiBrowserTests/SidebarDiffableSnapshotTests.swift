// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

private final class SnapshotSidebarItem: SidebarItem {
    let id: AnyHashable
    let title: String
    var childrenItems: [SidebarItem]
    private let isExpandableOverride: Bool?
    private let itemTypeOverride: SidebarItemType?

    init(
        id: String,
        title: String? = nil,
        children: [SidebarItem] = [],
        isExpandable: Bool? = nil,
        itemType: SidebarItemType? = nil
    ) {
        self.id = AnyHashable(id)
        self.title = title ?? id
        self.childrenItems = children
        self.isExpandableOverride = isExpandable
        self.itemTypeOverride = itemType
    }

    var url: String? { nil }
    var iconName: String? { nil }
    var faviconUrl: String? { nil }
    var isExpandable: Bool { isExpandableOverride ?? !childrenItems.isEmpty }
    var hasChildren: Bool { isExpandable }
    var depth: Int { 0 }
    var itemType: SidebarItemType { itemTypeOverride ?? (isExpandable ? .bookmarkFolder : .bookmark) }
    var isActive: Bool { false }
    var isSelectable: Bool { true }
    var isBookmark: Bool { true }

    func performAction(with owner: SidebarTabListItemOwner?) {}
}

@MainActor
private final class TabSectionChangeRecorder: TabSectionDelegate {
    private(set) var changes: [TabSectionChange] = []

    func tabSectionDidUpdate(with change: TabSectionChange) {
        changes.append(change)
    }

    func focusingTabChanged(_ tab: Tab?) {}
}

final class SidebarDiffableSnapshotTests: XCTestCase {
    func testSidebarSnapshotUsesStableItemIDs() {
        let child = SnapshotSidebarItem(id: "child")
        let parent = SnapshotSidebarItem(id: "parent", children: [child])

        let snapshot = SidebarDiffableSnapshotBuilder(rootItems: [parent]).makeSnapshot()

        XCTAssertEqual(snapshot.rootIDs, [AnyHashable("parent")])
        XCTAssertEqual(snapshot.childIDs(of: AnyHashable("parent")), [AnyHashable("child")])
        XCTAssertTrue(snapshot.item(for: AnyHashable("parent")) === parent)
        XCTAssertTrue(snapshot.item(for: AnyHashable("child")) === child)
    }

    func testSidebarSnapshotFiltersHiddenItem() {
        let hidden = SnapshotSidebarItem(id: "hidden")
        let visible = SnapshotSidebarItem(id: "visible")
        let parent = SnapshotSidebarItem(id: "parent", children: [hidden, visible])

        let snapshot = SidebarDiffableSnapshotBuilder(
            rootItems: [parent],
            hiddenItemID: AnyHashable("hidden")
        ).makeSnapshot()

        XCTAssertEqual(snapshot.childIDs(of: AnyHashable("parent")), [AnyHashable("visible")])
        XCTAssertNil(snapshot.item(for: AnyHashable("hidden")))
    }

    func testSidebarSnapshotInsertsVirtualItemAtRoot() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")
        let virtual = SnapshotSidebarItem(id: "virtual")

        let snapshot = SidebarDiffableSnapshotBuilder(
            rootItems: [first, second],
            virtualInsertion: .init(item: virtual, parentID: nil, index: 1)
        ).makeSnapshot()

        XCTAssertEqual(snapshot.rootIDs, [AnyHashable("first"), AnyHashable("virtual"), AnyHashable("second")])
        XCTAssertTrue(snapshot.item(for: AnyHashable("virtual")) === virtual)
    }

    func testSidebarSnapshotInsertsVirtualItemInParent() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")
        let virtual = SnapshotSidebarItem(id: "virtual")
        let parent = SnapshotSidebarItem(id: "parent", children: [first, second])

        let snapshot = SidebarDiffableSnapshotBuilder(
            rootItems: [parent],
            virtualInsertion: .init(item: virtual, parentID: AnyHashable("parent"), index: 1)
        ).makeSnapshot()

        XCTAssertEqual(
            snapshot.childIDs(of: AnyHashable("parent")),
            [AnyHashable("first"), AnyHashable("virtual"), AnyHashable("second")]
        )
    }

    func testSidebarSnapshotHidesRealItemAndInsertsVirtualReplacement() {
        let real = SnapshotSidebarItem(id: "real")
        let sibling = SnapshotSidebarItem(id: "sibling")
        let virtual = SnapshotSidebarItem(id: "virtual")
        let parent = SnapshotSidebarItem(id: "parent", children: [real, sibling])

        let snapshot = SidebarDiffableSnapshotBuilder(
            rootItems: [parent],
            virtualInsertion: .init(item: virtual, parentID: AnyHashable("parent"), index: 0),
            hiddenItemID: AnyHashable("real")
        ).makeSnapshot()

        XCTAssertEqual(
            snapshot.childIDs(of: AnyHashable("parent")),
            [AnyHashable("virtual"), AnyHashable("sibling")]
        )
        XCTAssertNil(snapshot.item(for: AnyHashable("real")))
        XCTAssertTrue(snapshot.item(for: AnyHashable("virtual")) === virtual)
    }

    func testSidebarSnapshotTreatsNonExpandableItemsAsLeaves() {
        let member = SnapshotSidebarItem(id: "member")
        let group = SnapshotSidebarItem(
            id: "group",
            children: [member],
            isExpandable: false,
            itemType: .tabGroup
        )

        let snapshot = SidebarDiffableSnapshotBuilder(rootItems: [group]).makeSnapshot()

        XCTAssertEqual(snapshot.rootIDs, [AnyHashable("group")])
        XCTAssertEqual(snapshot.childIDs(of: AnyHashable("group")), [])
        XCTAssertTrue(snapshot.item(for: AnyHashable("group")) === group)
        XCTAssertNil(snapshot.item(for: AnyHashable("member")))
    }

    func testStructureComparisonUsesCapturedChildrenWhenItemsMutateInPlace() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")
        let parent = SnapshotSidebarItem(
            id: "parent",
            children: [first],
            isExpandable: true
        )
        let accepted = SidebarDiffableSnapshotBuilder(rootItems: [parent]).makeSnapshot()

        parent.childrenItems = [second]
        let updated = SidebarDiffableSnapshotBuilder(rootItems: [parent]).makeSnapshot()

        XCTAssertTrue(
            SidebarTabListViewController.hasOutlineStructureChanges(
                from: accepted,
                to: updated
            )
        )
    }

    func testStructureComparisonIgnoresMemberChangesInsideNonExpandableGroup() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")
        let group = SnapshotSidebarItem(
            id: "group",
            children: [first],
            isExpandable: false,
            itemType: .tabGroup
        )
        let accepted = SidebarDiffableSnapshotBuilder(rootItems: [group]).makeSnapshot()

        group.childrenItems = [second]
        let updated = SidebarDiffableSnapshotBuilder(rootItems: [group]).makeSnapshot()

        XCTAssertFalse(
            SidebarTabListViewController.hasOutlineStructureChanges(
                from: accepted,
                to: updated
            )
        )
    }

    func testTabSectionRootItemsTreatsRepeatedObjectsAsUnchanged() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")

        XCTAssertFalse(
            TabSectionController.rootItemsChanged(
                from: [first, second],
                to: [first, second]
            )
        )
    }

    func testTabSectionRootItemsTreatsSameIDReplacementAsChanged() {
        let oldItem = SnapshotSidebarItem(id: "item")
        let replacement = SnapshotSidebarItem(id: "item")

        XCTAssertTrue(
            TabSectionController.rootItemsChanged(
                from: [oldItem],
                to: [replacement]
            )
        )
    }

    func testTabSectionRootItemsTreatsReorderAsChanged() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")

        XCTAssertTrue(
            TabSectionController.rootItemsChanged(
                from: [first, second],
                to: [second, first]
            )
        )
    }

    func testTabSectionRootItemsTreatsInsertAsChanged() {
        let first = SnapshotSidebarItem(id: "first")
        let second = SnapshotSidebarItem(id: "second")

        XCTAssertTrue(
            TabSectionController.rootItemsChanged(
                from: [first],
                to: [first, second]
            )
        )
    }
}

@MainActor
final class SidebarTabSectionFastPathTests: XCTestCase {
    func testSpaceRootAppearsForFirstItemAndDisappearsAfterLastItemIsRemoved() throws {
        let state = try makeState()
        let tab = seedActiveTab(in: state, guid: 713)
        let (controller, outline) = try makeActiveSidebar(for: state)
        let (floating, floatingOutline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false); floating.setActive(false) }
        guard waitUntil({ state.bookmarkManager.didApplyFirstStoreDelivery && outline.row(forItem: tab) >= 0 }) else { return }

        func hasRoot(_ view: NSOutlineView) -> Bool {
            (0..<view.numberOfRows).contains { view.item(atRow: $0) is SpaceRootSidebarItem }
        }
        func hasSeparator(_ view: NSOutlineView) -> Bool {
            (0..<view.numberOfRows).contains { view.item(atRow: $0) is SeparatorItem }
        }
        XCTAssertFalse(hasRoot(outline))
        XCTAssertFalse(hasRoot(floatingOutline))
        XCTAssertTrue(hasSeparator(outline), "The tab section still has its separator")
        XCTAssertNil(controller.spaceRootDropIndex(item: nil, index: 0))

        for isFolder in [true, false] {
            let guid = UUID().uuidString
            if isFolder {
                state.bookmarkManager.addFolder(title: "Folder", guid: guid)
            } else {
                state.localStore.createBookmark(url: "https://bookmark.example", title: "Bookmark",
                                                profileId: state.profileId, parentId: nil,
                                                guid: guid, spaceId: state.spaceId)
            }
            guard waitUntil({ hasRoot(outline) && hasRoot(floatingOutline) }) else { return }
            let item = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: guid))
            XCTAssertTrue(hasSeparator(outline))
            let root = try XCTUnwrap(outline.item(atRow: 0) as? SpaceRootSidebarItem)
            if state.isBookmarkRootExpanded {
                controller.toggleItemExpanded(root)
                guard waitUntil({ !outline.isItemExpanded(root) }) else { return }
            }
            XCTAssertTrue(hasRoot(outline), "A collapsed root still represents existing items")
            state.bookmarkManager.removeBookmark(item)
            guard waitUntil({ !hasRoot(outline) && !hasRoot(floatingOutline) }) else { return }
            XCTAssertTrue(hasSeparator(outline), "The tab section still has its separator")
            XCTAssertTrue(hasSeparator(floatingOutline))
            XCTAssertGreaterThanOrEqual(outline.row(forItem: tab), 0)
            XCTAssertNil(controller.spaceRootDropIndex(item: root, index: 0))
        }
    }

    func testFastSecondClickOnSpaceRootTogglesAgain() throws {
        let state = try makeState()
        state.bookmarkManager.addFolder(title: "Folder", guid: "space-root-double-click")
        let (controller, outline) = try makeActiveSidebar(for: state)
        let window = NSWindow(contentRect: controller.view.frame, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(controller.view)
        defer { controller.setActive(false); window.close() }
        guard waitUntil({ outline.item(atRow: 0) is SpaceRootSidebarItem }) else { return }
        let rect = outline.rect(ofRow: 0)
        let point = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        func click(count: Int) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            }
            // The outline's tracking loop consumes the queued mouseUp.
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            outline.mouseDown(with: try event(.leftMouseDown))
        }
        XCTAssertTrue(state.isBookmarkRootExpanded)
        try click(count: 1)
        XCTAssertFalse(state.isBookmarkRootExpanded)
        // AppKit routes the second click of a double-click to `doubleAction`.
        try click(count: 2)
        XCTAssertTrue(state.isBookmarkRootExpanded)
    }

    func testSpaceRootIndentsBookmarksAndSharesCollapseAcrossSidebarSurfaces() throws {
        let state = try makeState()
        state.bookmarkManager.addFolder(title: "Folder", guid: "space-root-folder")
        guard waitUntil({ state.bookmarkManager.bookmark(withGuid: "space-root-folder") != nil }) else { return }
        let folder = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: "space-root-folder"))
        state.bookmarkManager.addBookmark(title: "Child", url: "https://child.example", to: folder)
        guard waitUntil({ !folder.children.isEmpty }) else { return }
        let child = try XCTUnwrap(folder.children.first)
        let (controller, outline) = try makeActiveSidebar(for: state)
        let (floating, floatingOutline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false); floating.setActive(false) }
        guard waitUntil({ outline.row(forItem: folder) >= 0 && floatingOutline.row(forItem: folder) >= 0 }) else { return }
        let root = try XCTUnwrap(outline.item(atRow: 0) as? SpaceRootSidebarItem)
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: 0, makeIfNecessary: true) as? SpaceRootCellView)
        cell.layoutSubtreeIfNeeded()
        let chevron = try XCTUnwrap(cell.backgoundView.subviews.compactMap { $0 as? SpaceRootChevronView }.first)
        XCTAssertEqual(cos(chevron.rotationAngle), 0, accuracy: 0.001,
                       "The expanded chevron must remain vertical after AppKit layout")
        XCTAssertEqual(chevron.layer?.sublayers?.first?.transform.m11 ?? 1, 0, accuracy: 0.001)
        XCTAssertNil(controller.outlineView(outline, pasteboardWriterForItem: root))
        XCTAssertNil(folder.parent, "The presentation root must not change persisted bookmark ownership")
        XCTAssertEqual(outline.level(forItem: folder), 1)
        controller.toggleItemExpanded(folder)
        guard waitUntil({ outline.isItemExpanded(folder) && folder.isExpanded }) else { return }
        controller.toggleItemExpanded(root)
        guard waitUntil({ !outline.isItemExpanded(root) && floatingOutline.row(forItem: folder) == -1 }) else { return }
        XCTAssertTrue(folder.isExpanded)
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(chevron.rotationAngle, 0)
        XCTAssertEqual(outline.row(forItem: child), -1)
        XCTAssertNotNil((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? SidebarItem)?.itemType == .newTabButton })
        controller.toggleItemExpanded(root)
        guard waitUntil({ outline.row(forItem: child) >= 0 && floatingOutline.row(forItem: folder) >= 0 }) else { return }
        XCTAssertEqual(outline.level(forItem: child), 2)
        XCTAssertTrue(folder.isExpanded)
    }

    func testFolderCommandsToggleEveryFolderAndKeepTheFocusedBookmarkVisible() throws {
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let previousLayout = UserDefaults.standard.object(forKey: layoutKey)
        defer { UserDefaults.standard.set(previousLayout, forKey: layoutKey) }
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        let state = try makeState(spaceId: LocalStore.defaultSpaceId)
        state.layoutMode = .balanced
        XCTAssertFalse(state.canPerformOmniboxCommand(.expandAllFolders), "There is no folder yet")
        let outerId = "folder-commands-outer", innerId = "folder-commands-inner", activeId = "folder-commands-active"
        state.localStore.createDirectory(title: "Outer", profileId: state.profileId, parentId: nil,
                                         guid: outerId, spaceId: state.spaceId)
        state.localStore.createDirectory(title: "Inner", profileId: state.profileId, parentId: outerId,
                                         guid: innerId, spaceId: state.spaceId)
        state.localStore.createBookmark(url: "https://active.example", title: "Active", profileId: state.profileId,
                                        parentId: innerId, guid: activeId, spaceId: state.spaceId)
        guard waitUntil({ state.bookmarkManager.bookmark(withGuid: activeId) != nil }) else { return }
        func bookmark(_ guid: String) throws -> Bookmark {
            try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: guid))
        }
        let (controller, outline) = try makeActiveSidebar(for: state)
        let (floating, floatingOutline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false); floating.setActive(false) }
        let outlines = [outline, floatingOutline]
        let outer = try bookmark(outerId), inner = try bookmark(innerId), active = try bookmark(activeId)
        guard waitUntil({ outlines.allSatisfy { $0.row(forItem: outer) >= 0 } }) else { return }
        for command in [OmniboxCommand.expandAllFolders, .collapseAllFolders] {
            XCTAssertTrue(state.canPerformOmniboxCommand(command))
        }

        state.isBookmarkRootExpanded = false
        guard waitUntil({ outlines.allSatisfy { $0.row(forItem: outer) < 0 } }) else { return }
        state.setAllBookmarkFoldersExpanded(true)
        guard waitUntil({ outlines.allSatisfy { $0.row(forItem: active) >= 0 } }) else { return }
        XCTAssertTrue(state.isBookmarkRootExpanded)
        XCTAssertTrue(outer.isExpanded && inner.isExpanded)

        let tab = seedActiveTab(in: state, guid: 713)
        tab.guidInLocalDB = active.guid
        active.isOpened = true
        state.setAllBookmarkFoldersExpanded(false)
        guard waitUntil({ outlines.allSatisfy { view in
            view.row(forItem: active) < 0 && (0..<view.numberOfRows).contains {
                view.item(atRow: $0) is SidebarTabListViewController.FocusedBookmarkSidebarItem
            }
        } }) else { return }
        XCTAssertFalse(outer.isExpanded || inner.isExpanded)

        controller.toggleItemExpanded(outer)
        guard waitUntil({ outline.row(forItem: inner) >= 0 }) else { return }
        XCTAssertFalse(outline.isItemExpanded(inner), "A nested folder stays collapsed when its parent opens")

        state.layoutMode = .comfortable
        XCTAssertFalse(state.canPerformOmniboxCommand(.expandAllFolders))
        XCTAssertFalse(state.canPerformOmniboxCommand(.collapseAllFolders))
    }

    func testSpaceRootCollapseIsRememberedPerSpace() throws {
        let state = try makeState()
        let other = try makeState()
        state.isBookmarkRootExpanded = false
        XCTAssertFalse(try makeState(spaceId: state.spaceId).isBookmarkRootExpanded)
        XCTAssertTrue(try makeState(spaceId: other.spaceId).isBookmarkRootExpanded)
        state.isBookmarkRootExpanded = true
        XCTAssertTrue(try makeState(spaceId: state.spaceId).isBookmarkRootExpanded)
    }

    func testCollapsedSpaceRootStillRestoresAutosavedFolders() throws {
        let autosaveKey = "NSOutlineView Items SidebarTabList"
        let savedItems = UserDefaults.standard.object(forKey: autosaveKey)
        defer { UserDefaults.standard.set(savedItems, forKey: autosaveKey) }
        let state = try makeState()
        state.isBookmarkRootExpanded = false
        let guid = "collapsed-root-folder"
        UserDefaults.standard.set([guid], forKey: autosaveKey)
        let (controller, outline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false) }
        state.bookmarkManager.addFolder(title: "Folder", guid: guid)
        guard waitUntil({ outline.autosaveName != nil && outline.item(atRow: 0) is SpaceRootSidebarItem }) else { return }
        let root = try XCTUnwrap(outline.item(atRow: 0) as? SpaceRootSidebarItem)
        let folder = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: guid))
        XCTAssertFalse(outline.isItemExpanded(root))
        XCTAssertFalse(state.isBookmarkRootExpanded)
        XCTAssertTrue(folder.isExpanded)
        state.bookmarkManager.addBookmark(title: "Child", url: "https://child.example", to: folder)
        guard waitUntil({ !folder.children.isEmpty }) else { return }
        let child = try XCTUnwrap(folder.children.first)
        controller.toggleItemExpanded(root)
        guard waitUntil({ outline.row(forItem: child) >= 0 }) else { return }
        XCTAssertTrue(outline.isItemExpanded(folder))
    }

    func testCollapsedSpaceRootKeepsFocusedBookmarkBelowHeaderAndRestoresAfterReactivation() throws {
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let previousLayout = UserDefaults.standard.object(forKey: layoutKey)
        defer { UserDefaults.standard.set(previousLayout, forKey: layoutKey) }
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        let state = try makeState()
        let guid = "space-root-active"
        state.localStore.createBookmark(url: "https://active.example", title: "Active", profileId: state.profileId,
                                        parentId: nil, guid: guid, spaceId: state.spaceId)
        guard waitUntil({ state.bookmarkManager.bookmark(withGuid: guid) != nil }) else { return }
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: guid))
        let tab = seedActiveTab(in: state, guid: 712)
        tab.guidInLocalDB = guid
        bookmark.isOpened = true
        let (controller, outline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false) }
        guard waitUntil({ outline.row(forItem: bookmark) >= 0 }) else { return }
        let root = try XCTUnwrap(outline.item(atRow: 0) as? SpaceRootSidebarItem)
        controller.toggleItemExpanded(root)
        guard waitUntil({ !outline.isItemExpanded(root) && outline.item(atRow: 1) is SidebarTabListViewController.FocusedBookmarkSidebarItem }) else { return }
        let proxy = try XCTUnwrap(outline.item(atRow: 1) as? SidebarTabListViewController.FocusedBookmarkSidebarItem)
        XCTAssertTrue(proxy.underlyingBookmark === bookmark)
        XCTAssertEqual(proxy.indentationLevelOverride, 1)
        XCTAssertEqual(state.visibleBookmarkTabs.map(\.guid), [guid])
        XCTAssertEqual(outline.row(forItem: bookmark), -1)
        controller.setActive(false)
        controller.setActive(true)
        guard waitUntil({ outline.item(atRow: 1) is SidebarTabListViewController.FocusedBookmarkSidebarItem }) else { return }
        XCTAssertFalse(state.isBookmarkRootExpanded)
        controller.toggleItemExpanded(root)
        guard waitUntil({ outline.row(forItem: bookmark) >= 0 }) else { return }
        XCTAssertFalse((0..<outline.numberOfRows).contains { outline.item(atRow: $0) is SidebarTabListViewController.FocusedBookmarkSidebarItem })
    }

    func testSpaceRootDropCoordinatesDoNotUseBookmarkCountAsTabOffset() throws {
        let state = try makeState()
        for index in 0..<5 {
            state.localStore.createBookmark(url: "https://example.test/\(index)", title: "Bookmark \(index)",
                                            profileId: state.profileId, parentId: nil, guid: "root-drop-\(index)", spaceId: state.spaceId)
        }
        guard waitUntil({ state.bookmarkManager.rootFolder.children.count == 5 }) else { return }
        let (controller, outline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false) }
        guard waitUntil({ outline.item(atRow: 0) is SpaceRootSidebarItem }) else { return }
        let root = try XCTUnwrap(outline.item(atRow: 0) as? SpaceRootSidebarItem)
        XCTAssertEqual(controller.spaceRootDropIndex(item: root, index: 4), 4)
        XCTAssertEqual(controller.spaceRootDropIndex(item: nil, index: 1), 5)
        XCTAssertNil(controller.spaceRootDropIndex(item: nil, index: 2), "New Tab belongs to the normal-tab section")
        let fourth = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: "root-drop-3"))
        XCTAssertEqual(controller.spaceRootDropIndex(item: fourth, index: NSOutlineViewDropOnItemIndex), 3)
        controller.toggleItemExpanded(root)
        guard waitUntil({ !outline.isItemExpanded(root) }) else { return }
        XCTAssertNil(controller.spaceRootDropIndex(item: nil, index: 2))
    }


    func testCreateSpaceOverlaySuppressionHidesOutlineTrackingSubtreeWithoutHidingLayoutRoot() throws {
        let state = try makeState()
        let (controller, _) = try makeActiveSidebar(for: state)
        let scrollView = try XCTUnwrap(
            controller.view.subviews.compactMap { $0 as? NSScrollView }.first
        )

        controller.setCreateSpaceOverlayInteractionSuppressed(true)

        XCTAssertTrue(scrollView.isHidden)
        XCTAssertFalse(controller.view.isHidden)

        controller.setCreateSpaceOverlayInteractionSuppressed(false)

        XCTAssertFalse(scrollView.isHidden)
    }

    func testCreateSpaceOverlaySuppressionHidesPinnedTrackingRoot() throws {
        let controller = PinnedTabViewController(state: try makeState())
        controller.loadViewIfNeeded()

        controller.setCreateSpaceOverlayInteractionSuppressed(true)
        XCTAssertTrue(controller.view.isHidden)

        controller.setCreateSpaceOverlayInteractionSuppressed(false)
        XCTAssertFalse(controller.view.isHidden)
    }

    func testCreateSpaceOverlaySuppressionHidesFloatingNewTabAcrossLayoutAndRecreation() throws {
        let key = "newTabsAtTop"
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let oldPreference = UserDefaults.standard.object(forKey: key)
        let oldLayout = UserDefaults.standard.object(forKey: layoutKey)
        defer {
            UserDefaults.standard.set(oldPreference, forKey: key)
            UserDefaults.standard.set(oldLayout, forKey: layoutKey)
        }
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        for atTop in [true, false] {
            UserDefaults.standard.set(atTop, forKey: key)
            let state = try makeState()
            state.tabs = (0..<40).map { index in
                Tab(guid: 1000 + index, url: "https://tab.example/\(index)",
                    isActive: false, index: index, title: "Tab \(index)")
            }
            state.updateNormalTabs()
            let (controller, outlineView) = try makeActiveSidebar(for: state)
            defer { controller.setActive(false) }
            let scrollView = try XCTUnwrap(outlineView.enclosingScrollView)
            guard waitUntil({ outlineView.numberOfRows >= 41 }) else { return }
            controller.view.layoutSubtreeIfNeeded()
            let newTabRow = try XCTUnwrap((0..<outlineView.numberOfRows).first {
                (outlineView.item(atRow: $0) as? SidebarItem)?.itemType == .newTabButton
            })
            let buttonRect = outlineView.rect(ofRow: newTabRow)
            let floatingOffset = atTop ? buttonRect.maxY + 1 : 0
            let inlineOffset = atTop ? 0 : max(0, buttonRect.maxY - scrollView.contentView.bounds.height)

            func scroll(to offset: CGFloat) {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: offset))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                controller.viewDidLayout()
            }

            scroll(to: floatingOffset)
            let floatingView = try XCTUnwrap(
                controller.view.subviews.compactMap { $0 as? FloatingNewTabView }.first
            )
            XCTAssertFalse(floatingView.isHidden)

            controller.setCreateSpaceOverlayInteractionSuppressed(true)
            XCTAssertTrue(floatingView.isHidden)
            XCTAssertFalse(controller.view.isHidden)
            controller.viewDidLayout()
            XCTAssertTrue(floatingView.isHidden)

            scroll(to: inlineOffset)
            XCTAssertNil(floatingView.superview)
            scroll(to: floatingOffset)
            let recreatedView = try XCTUnwrap(
                controller.view.subviews.compactMap { $0 as? FloatingNewTabView }.first
            )
            XCTAssertTrue(recreatedView.isHidden)
            XCTAssertTrue(recreatedView.cellView.isHiddenOrHasHiddenAncestor)

            controller.setCreateSpaceOverlayInteractionSuppressed(false)
            XCTAssertFalse(recreatedView.isHidden)
            XCTAssertFalse(scrollView.isHidden)
        }
    }

    func testCreateSpaceOverlaySuppressionHidesBottomBarHostingContentOnly() throws {
        let bottomBar = SidebarBottomBarSwiftUIView()
        let hostingView = try XCTUnwrap(bottomBar.subviews.first)

        bottomBar.setCreateSpaceOverlayInteractionSuppressed(true)

        XCTAssertTrue(hostingView.isHidden)
        XCTAssertFalse(bottomBar.isHidden)

        bottomBar.setCreateSpaceOverlayInteractionSuppressed(false)

        XCTAssertFalse(hostingView.isHidden)
    }

    private var tempDirectories: [URL] = []
    private let collapsedRootsKey = "SidebarCollapsedBookmarkRootSpaceIds"
    private var savedCollapsedRoots: Any?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedCollapsedRoots = UserDefaults.standard.object(forKey: collapsedRootsKey)
    }

    override func tearDownWithError() throws {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        UserDefaults.standard.set(savedCollapsedRoots, forKey: collapsedRootsKey)
        try super.tearDownWithError()
    }

    func testNoOpTabSectionUpdateRefreshesSelectionAndVisibleBookmarks() throws {
        let state = try makeState()
        let bookmarkGuid = "fast-path-bookmark"
        state.localStore.createBookmark(
            url: "https://bookmark.example",
            title: "Bookmark",
            profileId: state.profileId,
            parentId: nil,
            guid: bookmarkGuid,
            spaceId: state.spaceId
        )
        guard waitUntil({
            state.bookmarkManager.bookmark(withGuid: bookmarkGuid) != nil
        }) else { return }
        let bookmark = try XCTUnwrap(state.bookmarkManager.bookmark(withGuid: bookmarkGuid))
        let tab = seedActiveTab(in: state, guid: 101)
        let (controller, outlineView) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false) }
        guard waitUntil({
            outlineView.row(forItem: bookmark) >= 0
                && outlineView.row(forItem: tab) >= 0
                && state.visibleBookmarkTabs.map(\.guid) == [bookmarkGuid]
        }) else { return }
        waitForMainQueueUpdates()

        outlineView.deselectAll(nil)
        state.visibleBookmarkTabs = []

        controller.tabSectionDidUpdate(with: TabSectionChange(
            rootItemsChanged: false,
            affectedGroupTokens: [],
            affectedSplitIds: []
        ))

        XCTAssertEqual(
            outlineView.selectedRowIndexes,
            IndexSet(integer: outlineView.row(forItem: tab))
        )
        guard waitUntil({
            state.visibleBookmarkTabs.map(\.guid) == [bookmarkGuid]
        }) else { return }
    }

    func testSameIDReplacementUsesFullDiffablePath() throws {
        let state = try makeState()
        let oldTab = seedActiveTab(in: state, guid: 201)
        let (controller, outlineView) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false) }
        guard waitUntil({
            outlineView.row(forItem: oldTab) >= 0
        }) else { return }

        let replacement = Tab(
            guid: oldTab.guid,
            url: "https://replacement.example",
            isActive: true,
            index: 0,
            title: "Replacement"
        )
        state.tabs = [replacement]
        state.updateNormalTabs()

        guard waitUntil({
            (0..<outlineView.numberOfRows).contains { row in
                (outlineView.item(atRow: row) as? Tab) === replacement
            }
        }) else { return }
        XCTAssertFalse((0..<outlineView.numberOfRows).contains { row in
            (outlineView.item(atRow: row) as? Tab) === oldTab
        })
    }

    func testBottomNewTabPreferencePlacesStableButtonAfterTabs() throws {
        let key = "newTabsAtTop"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let state = try makeState()
        _ = seedActiveTab(in: state, guid: 901)
        let section = TabSectionController()
        section.browserState = state
        XCTAssertEqual(section.tabItems.first?.itemType, .tab)
        XCTAssertEqual(section.tabItems.last?.itemType, .newTabButton)
    }

    func testNewTabButtonMovesLiveWithPreferenceAndDestinationLayout() throws {
        let key = "newTabsAtTop"
        let oldPreference = UserDefaults.standard.object(forKey: key)
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let oldLayout = UserDefaults.standard.object(forKey: layoutKey)
        UserDefaults.standard.set(false, forKey: key)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        defer {
            UserDefaults.standard.set(oldPreference, forKey: key)
            UserDefaults.standard.set(oldLayout, forKey: layoutKey)
        }
        let state = try makeState()
        _ = seedActiveTab(in: state, guid: 902)
        let section = TabSectionController()
        section.browserState = state
        let button = try XCTUnwrap(section.tabItems.last)
        XCTAssertEqual(button.itemType, .newTabButton)
        UserDefaults.standard.set(true, forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        guard waitUntil({ section.tabItems.first?.itemType == .newTabButton }) else { return }
        XCTAssertTrue(section.tabItems.first === button)
        state.layoutMode = .comfortable
        guard waitUntil({ section.tabItems.last?.itemType == .newTabButton }) else { return }
        XCTAssertTrue(section.tabItems.last === button)
        state.layoutMode = .performance
        guard waitUntil({ section.tabItems.first?.itemType == .newTabButton }) else { return }
        XCTAssertTrue(section.tabItems.first === button)
    }

    func testPreferenceChangeAfterDestinationLayoutChangeDoesNotUseStalePolicyCache() throws {
        let key = PhiPreferences.GeneralSettings.newTabsAtTop.rawValue
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let oldPreference = UserDefaults.standard.object(forKey: key)
        let oldLayout = UserDefaults.standard.object(forKey: layoutKey)
        defer {
            UserDefaults.standard.set(oldPreference, forKey: key)
            UserDefaults.standard.set(oldLayout, forKey: layoutKey)
        }
        UserDefaults.standard.set(true, forKey: key)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        let state = try makeState()
        _ = seedActiveTab(in: state, guid: 903)
        state.layoutMode = .comfortable
        let section = TabSectionController()
        section.browserState = state
        XCTAssertEqual(section.tabItems.last?.itemType, .newTabButton)
        state.layoutMode = .performance
        guard waitUntil({ section.tabItems.first?.itemType == .newTabButton }) else { return }
        UserDefaults.standard.set(false, forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        guard waitUntil({ section.tabItems.last?.itemType == .newTabButton }) else { return }
    }

    func testBottomButtonDropMappingDoesNotTreatSecondTabAsFirst() throws {
        let key = "newTabsAtTop"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let state = try makeState()
        let tabs = (1...3).map { Tab(guid: $0, url: "https://tab.example/\($0)", isActive: false, index: $0 - 1) }
        state.tabs = tabs
        state.updateNormalTabs()
        let (controller, outline) = try makeActiveSidebar(for: state)
        defer { controller.setActive(false) }
        guard waitUntil({ outline.row(forItem: tabs[1]) >= 0 }) else { return }
        XCTAssertEqual(controller.calculateTabDestinationIndex(from: outline.row(forItem: tabs[1])), 1)
        let buttonRow = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? SidebarItem)?.itemType == .newTabButton
        })
        XCTAssertEqual(controller.calculateTabDestinationIndex(from: buttonRow), 3)
        XCTAssertEqual(controller.calculateTabDestinationIndex(from: buttonRow + 1), 3)
    }

    func testButtonDropMappingPreservesFourPaneBoundaryAndEmptyList() throws {
        let key = "newTabsAtTop"
        let previous = UserDefaults.standard.object(forKey: key)
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let oldLayout = UserDefaults.standard.object(forKey: layoutKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        defer {
            UserDefaults.standard.set(previous, forKey: key)
            UserDefaults.standard.set(oldLayout, forKey: layoutKey)
        }
        for atTop in [false, true] {
            UserDefaults.standard.set(atTop, forKey: key)
            let state = try makeState()
            let tabs = (1...4).map { Tab(guid: $0, url: "https://tab.example/\($0)", isActive: false, index: $0 - 1) }
            state.tabs = tabs
            state.splits = [SplitGroup(id: "four", tabIds: [1, 2, 3, 4], layout: .vertical,
                                      fractions: SplitGroup.equalFractions(paneCount: 4))]
            state.updateNormalTabs()
            let (controller, outline) = try makeActiveSidebar(for: state)
            defer { controller.setActive(false) }
            guard waitUntil({ (0..<outline.numberOfRows).contains { outline.item(atRow: $0) is SplitSidebarItem } }) else { return }
            let splitRow = try XCTUnwrap((0..<outline.numberOfRows).first { outline.item(atRow: $0) is SplitSidebarItem })
            XCTAssertEqual(controller.calculateTabDestinationIndex(from: splitRow), 0)
            XCTAssertEqual(controller.calculateTabDestinationIndex(from: splitRow + 1), 4)
            state.tabs = []
            state.updateNormalTabs()
            guard waitUntil({ !(0..<outline.numberOfRows).contains { outline.item(atRow: $0) is SplitSidebarItem } }) else { return }
            let buttonRow = try XCTUnwrap((0..<outline.numberOfRows).first {
                (outline.item(atRow: $0) as? SidebarItem)?.itemType == .newTabButton
            })
            XCTAssertEqual(controller.calculateTabDestinationIndex(from: buttonRow), 0)
        }
    }

    func testPlainTabInsertionReportsOnlyARootChange() throws {
        let state = try makeState()
        let existingTab = seedActiveTab(in: state, guid: 301)
        let recorder = TabSectionChangeRecorder()
        let sectionController = TabSectionController()
        sectionController.delegate = recorder
        sectionController.browserState = state

        let insertedTab = Tab(
            guid: 302,
            url: "https://inserted.example",
            isActive: false,
            index: 1,
            title: "Inserted"
        )
        state.tabs = [existingTab, insertedTab]
        state.updateNormalTabs()

        guard waitUntil({
            recorder.changes.contains { $0.rootItemsChanged }
        }) else { return }
        let change = try XCTUnwrap(
            recorder.changes.first { $0.rootItemsChanged }
        )
        XCTAssertTrue(change.affectedGroupTokens.isEmpty)
        XCTAssertTrue(change.affectedSplitIds.isEmpty)
    }

    func testLeavingGroupReportsRootAndGroupChanges() throws {
        let state = try makeState()
        let first = Tab(
            guid: 401,
            url: "https://first.example",
            isActive: true,
            index: 0,
            title: "First"
        )
        let second = Tab(
            guid: 402,
            url: "https://second.example",
            isActive: false,
            index: 1,
            title: "Second"
        )
        state.tabs = [first, second]
        state.updateNormalTabs()
        state.handleTabGroupCreated(
            token: "group",
            title: "Group",
            color: .blue,
            isCollapsed: false,
            initialTabIds: [first.guid, second.guid]
        )

        let recorder = TabSectionChangeRecorder()
        let sectionController = TabSectionController()
        sectionController.delegate = recorder
        sectionController.browserState = state

        state.handleTabLeftGroup(tabId: first.guid, token: "group")

        guard waitUntil({
            recorder.changes.contains {
                $0.rootItemsChanged && $0.affectedGroupTokens.contains("group")
            }
        }) else { return }
        let change = try XCTUnwrap(
            recorder.changes.first {
                $0.rootItemsChanged && $0.affectedGroupTokens.contains("group")
            }
        )
        XCTAssertTrue(change.affectedSplitIds.isEmpty)
    }

    private func makeState(spaceId: String = UUID().uuidString) throws -> BrowserState {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let store = LocalStore(
            account: Account(userID: UUID().uuidString),
            storeDirectoryURL: directory
        )
        return BrowserState(windowId: 7, localStore: store, profileId: "Default", spaceId: spaceId)
    }

    private func seedActiveTab(in state: BrowserState, guid: Int) -> Tab {
        let tab = Tab(
            guid: guid,
            url: "https://tab.example",
            isActive: true,
            index: 0,
            title: "Tab"
        )
        state.tabs = [tab]
        state.updateNormalTabs()
        state.focuseTab(tab)
        return tab
    }

    private func makeActiveSidebar(
        for state: BrowserState
    ) throws -> (SidebarTabListViewController, SideBarOutlineView) {
        let controller = SidebarTabListViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 640)
        controller.setActive(true)
        controller.view.layoutSubtreeIfNeeded()
        let scrollView = try XCTUnwrap(
            controller.view.subviews.compactMap { $0 as? NSScrollView }.first
        )
        let outlineView = try XCTUnwrap(scrollView.documentView as? SideBarOutlineView)
        return (controller, outlineView)
    }

    private func waitForMainQueueUpdates() {
        let updatesFinished = expectation(description: "Main queue updates finished")
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                updatesFinished.fulfill()
            }
        }
        wait(for: [updatesFinished], timeout: 1)
    }

    @discardableResult
    private func waitUntil(
        timeout: TimeInterval = 1,
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("Condition was not met before timeout.", file: file, line: line)
        return false
    }
}
