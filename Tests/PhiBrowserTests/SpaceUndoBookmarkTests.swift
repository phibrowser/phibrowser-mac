// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

/// On the data core's integration branch the bookmarks live in the core
/// (step T): the store is the core-backed fixture's, its Spaces are seeded
/// through the core, and the core mints every ID, which the tests take from
/// the facade's answers.
@MainActor
final class SpaceUndoBookmarkTests: XCTestCase {
    private var core: CoreBackedStore!
    private var store: LocalStore!
    private var spaceIds: [String: String] = [:]
    private var state: BrowserState!

    private var manager: BookmarkManager { state.bookmarkManager }
    private var undoWindow: TestUndoWindow!
    private var titles: [String] { manager.rootFolder.children.map(\.title) }

    override func setUp() async throws {
        core = try await CoreBackedStore.make()
        store = core.store
        spaceIds = try await core.seedSpaces(["a", "b"], iconName: "star")
        state = BrowserState(windowId: -301, localStore: store, profileId: LocalStore.defaultProfileId,
                             spaceId: try XCTUnwrap(spaceIds["a"]))
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
        _ = manager
        await settle()
    }

    override func tearDown() async throws {
        if let state { OverlayToastCenter.shared.clearWindow(windowId: state.windowId) }
        TestUndoWindow.uninstall()
        undoWindow = nil
        state = nil
        store = nil
        core = nil
        await CoreBackedStore.closeAll()
    }

    /// Lets the facade's writes land and the window's tree take the core's
    /// delivery.
    private func settle() async {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private func owner(_ key: String) throws -> BookmarkOwner {
        BookmarkOwner(profileId: LocalStore.defaultProfileId, spaceId: try XCTUnwrap(spaceIds[key]))
    }

    /// Adds a folder at the root and answers the ID the store gave it.
    private func addFolder(_ title: String, namedInline: Bool = false) throws -> String {
        try XCTUnwrap(manager.addFolder(title: title, namedInline: namedInline)?.ids.first)
    }

    private func undo() async {
        await SpaceUndoCenter.shared.perform(redo: false, in: undoWindow)
        await settle()
    }

    private func redo() async {
        await SpaceUndoCenter.shared.perform(redo: true, in: undoWindow)
        await settle()
    }

    func testAddIsUndoneAndRedoneAsANewBookmark() async throws {
        manager.addBookmark(title: "One", url: "https://one.example")
        await settle()
        let original = try XCTUnwrap(manager.rootFolder.children.first?.guid)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Add Bookmark")
        await undo()
        XCTAssertEqual(titles, [])
        await redo()
        XCTAssertEqual(titles, ["One"])
        XCTAssertNotEqual(manager.rootFolder.children.first?.guid, original)
        await undo()
        XCTAssertEqual(titles, [])
    }

    func testDeletedFolderComesBackWithItsChildrenIconAndPlace() async throws {
        manager.addBookmark(title: "Before", url: "https://before.example")
        let folderId = try addFolder("Folder")
        manager.addBookmark(title: "After", url: "https://after.example")
        await settle()
        let folder = try XCTUnwrap(manager.bookmark(withGuid: folderId))
        manager.addBookmark(title: "Nested 1", url: "https://n1.example", to: folder)
        manager.addBookmark(title: "Nested 2", url: "https://n2.example", to: folder)
        manager.updateFolderIcon(guid: folderId, iconName: "star")
        manager.updateFolderColor(guid: folderId, color: "#F25E6B")
        await settle()
        manager.removeBookmark(try XCTUnwrap(manager.bookmark(withGuid: folderId)))
        await settle()
        XCTAssertEqual(titles, ["Before", "After"])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Delete Bookmark")

        let toast = try XCTUnwrap(OverlayToastCenter.shared.visibleToasts(for: state.windowId).first)
        XCTAssertEqual(toast.message, "Folder deleted. Use ⌘Z to undo.")
        XCTAssertEqual(toast.messageKeycap, "⌘Z")
        XCTAssertEqual(toast.placement, .topTrailing)

        await undo()
        XCTAssertEqual(titles, ["Before", "Folder", "After"])
        let restored = try XCTUnwrap(manager.rootFolder.children.first { $0.title == "Folder" })
        XCTAssertEqual(restored.children.map(\.title), ["Nested 1", "Nested 2"])
        XCTAssertEqual(restored.folderIconName, "star")
        XCTAssertEqual(restored.folderColor, "#F25E6B")
        await redo()
        XCTAssertEqual(titles, ["Before", "After"])
    }

    func testDeletedFolderWithOnlyAColorComesBackWithIt() async throws {
        let folderId = try addFolder("Folder")
        await settle()
        manager.updateFolderColor(guid: folderId, color: "#F25E6B")
        await settle()
        manager.removeBookmark(try XCTUnwrap(manager.bookmark(withGuid: folderId)))
        await settle()
        XCTAssertEqual(titles, [])

        await undo()
        let restored = try XCTUnwrap(manager.rootFolder.children.first { $0.title == "Folder" })
        XCTAssertEqual(restored.folderColor, "#F25E6B")
    }

    func testRenameUndoesAndRedoesAndFollowsARecreatedBookmark() async throws {
        manager.addBookmark(title: "Old", url: "https://rename.example")
        await settle()
        let guid = try XCTUnwrap(manager.rootFolder.children.first?.guid)
        manager.updateBookmark(guid: guid, title: "New")
        await settle()
        manager.removeBookmark(try XCTUnwrap(manager.bookmark(withGuid: guid)))
        await settle()

        await undo()
        XCTAssertEqual(titles, ["New"])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Rename")
        await undo()
        XCTAssertEqual(titles, ["Old"])
        await redo()
        XCTAssertEqual(titles, ["New"])
    }

    func testEditingTitleAndAddressIsOneEntry() async throws {
        manager.addBookmark(title: "Old", url: "https://old.example")
        await settle()
        let guid = try XCTUnwrap(manager.rootFolder.children.first?.guid)
        state.undoGesture(BookmarkEditUndoCommand.editActionName) {
            manager.updateBookmark(guid: guid, title: "New", url: "new.example")
        }
        await settle()
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Edit Bookmark")

        await undo()
        XCTAssertEqual(manager.bookmark(withGuid: guid)?.title, "Old")
        XCTAssertEqual(manager.bookmark(withGuid: guid)?.url, "https://old.example")
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Add Bookmark")
        await redo()
        XCTAssertEqual(manager.bookmark(withGuid: guid)?.title, "New")
        XCTAssertEqual(manager.bookmark(withGuid: guid)?.url, "https://new.example")
    }

    func testEditsOutsideABrowserWindowAreNotRecorded() async throws {
        SpaceUndoCenter.shared.withoutRecording {
            manager.addBookmark(title: "Library", url: "https://library.example")
        }
        await settle()
        XCTAssertEqual(titles, ["Library"])
        XCTAssertFalse(SpaceUndoCenter.shared.canPerform(redo: false, in: undoWindow))
    }

    func testRenameChangedElsewhereIsDropped() async throws {
        manager.addBookmark(title: "Old", url: "https://changed.example")
        await settle()
        let guid = try XCTUnwrap(manager.rootFolder.children.first?.guid)
        manager.updateBookmark(guid: guid, title: "New")
        await settle()
        store.bookmarkStore.submit(.edit(id: guid, owner: try owner("a"), BookmarkEdit(title: "Synced")))
        await settle()
        let outcome = await SpaceUndoCenter.shared.perform(redo: false, in: undoWindow)
        XCTAssertEqual(outcome, .invalid)
        await settle()
        XCTAssertEqual(titles, ["Synced"])
    }

    func testChildRenameStillUndoesAfterItsFolderIsRestored() async throws {
        let parentId = try addFolder("Folder")
        await settle()
        let folder = try XCTUnwrap(manager.bookmark(withGuid: parentId))
        manager.addBookmark(title: "Old", url: "https://child.example", to: folder)
        await settle()
        let child = try XCTUnwrap(folder.children.first?.guid)
        manager.updateBookmark(guid: child, title: "New")
        await settle()
        manager.removeBookmark(try XCTUnwrap(manager.bookmark(withGuid: parentId)))
        await settle()

        await undo()
        await undo()
        XCTAssertEqual(manager.rootFolder.children.first?.children.map(\.title), ["Old"])
    }

    func testUndoingAnAddedFolderLeavesBookmarksMovedIntoIt() async throws {
        let targetId = try addFolder("Folder")
        await settle()
        undoWindow.undoHistory.removeAll()
        let newFolderId = try addFolder("New")
        await settle()
        store.bookmarkStore.submit(.createBookmark(BookmarkContent(url: "https://moved.example", title: "Moved"),
                                                   at: BookmarkDestination(owner: try owner("a"),
                                                                           parent: .folder(newFolderId)),
                                                   index: nil))
        await settle()
        let outcome = await SpaceUndoCenter.shared.perform(redo: false, in: undoWindow)
        XCTAssertEqual(outcome, .invalid)
        await settle()
        XCTAssertEqual(manager.bookmark(withGuid: newFolderId)?.children.map(\.title), ["Moved"])
    }

    func testNamingANewFolderIsPartOfItsAddition() async throws {
        let namedId = try addFolder("Untitled", namedInline: true)
        await settle()
        manager.updateBookmark(guid: namedId, title: "Work")
        await settle()
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Add Folder")
        manager.updateBookmark(guid: namedId, title: "Projects")
        await settle()
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Rename")

        await undo()
        XCTAssertEqual(titles, ["Work"])
        await undo()
        XCTAssertEqual(titles, [])
        await redo()
        XCTAssertEqual(titles, ["Work"])
    }

    func testRenameAfterKeepingTheDefaultNameIsItsOwnStep() async throws {
        let keptId = try addFolder("Untitled", namedInline: true)
        await settle()
        let folder = try XCTUnwrap(manager.bookmark(withGuid: keptId))
        manager.triggerRename(for: folder)
        manager.updateBookmark(guid: keptId, title: "Work")
        await settle()
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Rename")
    }

    private func addRootBookmarks(_ names: [String]) async {
        for name in names {
            manager.addBookmark(title: name, url: "https://\(name.lowercased()).example")
        }
        await settle()
        undoWindow.undoHistory.removeAll()
    }

    private func root(_ title: String) throws -> Bookmark {
        try XCTUnwrap(manager.rootFolder.children.first { $0.title == title })
    }

    func testReorderIsUndoneAndRedone() async throws {
        await addRootBookmarks(["A", "B", "C"])
        manager.moveBookmark(try root("A"), to: manager.rootFolder, at: 2)
        await settle()
        XCTAssertEqual(titles, ["B", "C", "A"])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move Bookmark")

        await undo()
        XCTAssertEqual(titles, ["A", "B", "C"])
        await redo()
        XCTAssertEqual(titles, ["B", "C", "A"])
    }

    func testMoveIntoAFolderIsUndone() async throws {
        await addRootBookmarks(["A", "B"])
        let targetId = try addFolder("Folder")
        await settle()
        let folder = try XCTUnwrap(manager.bookmark(withGuid: targetId))
        manager.moveBookmark(try root("A"), to: folder)
        await settle()
        XCTAssertEqual(titles, ["B", "Folder"])

        await undo()
        XCTAssertEqual(titles, ["A", "B", "Folder"])
        XCTAssertEqual(manager.bookmark(withGuid: targetId)?.children.count, 0)
        await redo()
        XCTAssertEqual(manager.bookmark(withGuid: targetId)?.children.map(\.title), ["A"])
    }

    func testMovingSeveralBookmarksRestoresTheirOrder() async throws {
        await addRootBookmarks(["A", "B", "C", "D"])
        let severalId = try addFolder("Folder")
        await settle()
        undoWindow.undoHistory.removeAll()
        let folder = try XCTUnwrap(manager.bookmark(withGuid: severalId))
        XCTAssertTrue(state.moveSelectedBookmarks(bookmarkGuids: [try root("A").guid, try root("C").guid], to: folder))
        await settle()
        XCTAssertEqual(titles, ["B", "D", "Folder"])
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move Bookmarks")

        await undo()
        XCTAssertEqual(titles, ["A", "B", "C", "D", "Folder"])
        await redo()
        XCTAssertEqual(titles, ["B", "D", "Folder"])
        XCTAssertEqual(manager.bookmark(withGuid: severalId)?.children.map(\.title), ["A", "C"])
    }

    func testFolderIconChangeUndoes() async throws {
        let iconFolderId = try addFolder("Folder")
        await settle()
        manager.updateFolderIcon(guid: iconFolderId, iconName: "star")
        await settle()
        await undo()
        XCTAssertEqual(manager.bookmark(withGuid: iconFolderId)?.folderIconName, "default")
        await redo()
        XCTAssertEqual(manager.bookmark(withGuid: iconFolderId)?.folderIconName, "star")
    }

    func testFolderColorChangeAndResetUndo() async throws {
        let folderId = try addFolder("Folder")
        await settle()
        func stored() -> String? { store.bookmarkStore.record(id: folderId)?.folderColor }

        manager.updateFolderColor(guid: folderId, color: "#F25E6B")
        await settle()
        XCTAssertEqual(stored(), "#F25E6B")
        manager.updateFolderColor(guid: folderId, color: nil)
        await settle()
        XCTAssertNil(stored())
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Change Color")

        await undo()
        XCTAssertEqual(manager.bookmark(withGuid: folderId)?.folderColor, "#F25E6B")
        XCTAssertEqual(stored(), "#F25E6B")
        await undo()
        XCTAssertNil(manager.bookmark(withGuid: folderId)?.folderColor)
        await redo()
        XCTAssertEqual(stored(), "#F25E6B")
    }

    func testFolderColorReachesTheFoldersOtherModelsAndItsCopy() async throws {
        let folderId = try addFolder("Folder")
        await settle()
        let other = BookmarkManager(store: store, scope: BookmarkManagementScope(
            accountId: store.account.userID, profileId: state.profileId, spaceId: state.spaceId))
        await settle()
        let otherFolder = try XCTUnwrap(other.bookmark(withGuid: folderId))

        manager.updateFolderColor(guid: folderId, color: "#6CBAD9")
        await settle()
        XCTAssertEqual(otherFolder.folderColor, "#6CBAD9")

        state.duplicateBookmark(guid: folderId)
        await settle()
        XCTAssertEqual(manager.rootFolder.children.map(\.folderColor), ["#6CBAD9", "#6CBAD9"])
    }

    @discardableResult
    private func addTab(_ guid: Int, url: String) -> Tab {
        let wrapper = PinnedScopeVariantWebContentWrapperSpy(urlString: url, title: nil)
        let tab = Tab(guid: guid, url: url, isActive: false, index: state.tabs.count, webContentView: wrapper, customGuid: nil)
        state.tabs.append(tab)
        state.updateNormalTabs()
        return tab
    }

    func testMovingATabIntoBookmarksIsUndoneAndRedone() async throws {
        let tab = addTab(1, url: "https://tab.example")
        XCTAssertTrue(state.moveNormalTab(tabId: 1, toBookmark: nil, index: nil))
        await settle()
        XCTAssertEqual(manager.rootFolder.children.count, 1)
        XCTAssertEqual(tab.guidInLocalDB, manager.rootFolder.children.first?.guid)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move to Bookmarks")

        await undo()
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
        XCTAssertNil(tab.guidInLocalDB)
        XCTAssertEqual(state.normalTabs.map(\.guid), [1])

        await redo()
        XCTAssertEqual(manager.rootFolder.children.count, 1)
        XCTAssertEqual(tab.guidInLocalDB, manager.rootFolder.children.first?.guid)
    }

    func testMovingAPinnedTabIntoBookmarksIsUndoneAndRedone() async throws {
        let tab = addTab(1, url: "https://pin.example")
        state.toggleTabPinStatus(1, guidInDB: nil)
        await settle()
        let pinnedGuid = try XCTUnwrap(tab.guidInLocalDB)
        undoWindow.undoHistory.removeAll()

        state.movePinnedTabOut(pinnedGuid: pinnedGuid, toBookmark: nil, index: 0)
        await settle()
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        XCTAssertEqual(tab.guidInLocalDB, manager.rootFolder.children.first?.guid)
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move to Bookmarks")

        await undo()
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
        XCTAssertEqual(state.pinnedTabs.map(\.url), ["https://pin.example"])
        XCTAssertTrue(state.isPinnedRecordTab(tab))

        await redo()
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        XCTAssertEqual(tab.guidInLocalDB, manager.rootFolder.children.first?.guid)
    }

    func testMovingAnOpenBookmarkIntoPinnedTabsIsUndoneAndRedone() async throws {
        let tab = addTab(1, url: "https://tab.example")
        XCTAssertTrue(state.moveNormalTab(tabId: 1, toBookmark: nil, index: nil))
        await settle()
        let bookmark = try XCTUnwrap(manager.rootFolder.children.first)
        undoWindow.undoHistory.removeAll()

        state.moveBookmarkOut(bookmark, toPinnedTabs: 0)
        await settle()
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
        XCTAssertTrue(state.isPinnedRecordTab(tab))
        XCTAssertEqual(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow), "Undo Move to Pinned Tabs")

        await undo()
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        XCTAssertEqual(manager.rootFolder.children.map(\.url), ["https://tab.example"])
        XCTAssertEqual(tab.guidInLocalDB, manager.rootFolder.children.first?.guid)

        await redo()
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
        XCTAssertTrue(state.isPinnedRecordTab(tab))
    }

    func testMovingSeveralBookmarksIntoPinnedTabsKeepsTheirOrderOnUndo() async throws {
        manager.addBookmark(title: "A", url: "https://a.example")
        manager.addBookmark(title: "B", url: "https://b.example")
        manager.addBookmark(title: "C", url: "https://c.example")
        await settle()
        let moved = Array(manager.rootFolder.children.prefix(2))
        undoWindow.undoHistory.removeAll()

        XCTAssertTrue(state.moveItemsToPinnedTabs(tabIds: [], bookmarks: moved, toPinnedTabs: 0))
        await settle()
        XCTAssertEqual(titles, ["C"])
        XCTAssertEqual(state.pinnedTabs.map(\.url), ["https://a.example", "https://b.example"])

        await undo()
        XCTAssertEqual(titles, ["A", "B", "C"])
        XCTAssertTrue(state.pinnedTabs.isEmpty)
        XCTAssertNil(SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow))
    }

    func testBookmarkMovedToAnotherSpaceComesBackToItsPlace() async throws {
        manager.addBookmark(title: "A", url: "https://a.example")
        manager.addBookmark(title: "B", url: "https://b.example")
        manager.addBookmark(title: "C", url: "https://c.example")
        await settle()
        let moved = try XCTUnwrap(manager.rootFolder.children.dropFirst().first)
        let command = BookmarkSpaceMoveUndoCommand(roots: [moved], in: state, to: try XCTUnwrap(spaceIds["b"]),
                                                   targetParentId: nil, destinationIndex: nil,
                                                   switchesWindow: false)
        store.bookmarkStore.submit(.moveToSpace(ids: [moved.guid], from: try owner("a"),
                                                to: BookmarkDestination(owner: try owner("b"), parent: .root),
                                                index: nil))
        await settle()
        XCTAssertEqual(titles, ["A", "C"])
        XCTAssertEqual(store.bookmarkStore.record(id: moved.guid)?.owner, try owner("b"))

        let outcome = await command.undo(in: SpaceUndoContext(browserState: state, window: undoWindow))
        await settle()
        XCTAssertEqual(outcome, .applied)
        XCTAssertEqual(titles, ["A", "B", "C"])
        XCTAssertEqual(store.bookmarkStore.record(id: moved.guid)?.owner, try owner("a"))
    }
}
