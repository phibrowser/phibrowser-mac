// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class LibrarySpaceContentsTests: XCTestCase {
    private var store: LocalStore!
    private var core: CoreBackedStore!
    private var directory: URL!
    private var subscriptions = Set<AnyCancellable>()
    /// The Spaces "a" (Profile "p") and "b" (Profile "q") and the IDs that
    /// the core gave them (step T).
    private var spaceIdsByKey: [String: String] = [:]

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        core = try await CoreBackedStore.make(profiles: [("p", "P"), ("q", "Q")])
        store = core.store
        try await core.editSpace(LocalStore.defaultSpaceId, name: "a", colorHex: "#000000", iconName: "star")
        spaceIdsByKey = [
            "a": LocalStore.defaultSpaceId,
            "b": try await core.addSpace(name: "b", profileId: "q", colorHex: "#000000", iconName: "star"),
        ]
    }

    override func tearDown() async throws {
        subscriptions.removeAll()
        await core?.close()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// The ID that the core gave the Space of `key`; any other key stands for
    /// itself (a Space the store does not hold).
    private func sid(_ key: String) -> String { spaceIdsByKey[key] ?? key }

    func testProfileScopedPinsRefreshAcrossCardsAndClearOnStoreClose() async throws {
        // A Pin of the Profile "p" under the store's Profile scope, seeded
        // through the core; both cards of "p" show it, a card of "q" none.
        let pin = try await core.addPin(url: "https://pin.example", title: "pin", profileId: "p", spaceId: sid("a"))
        let first = LibrarySpaceContents(store: store, space: space(sid("a"), profileID: "p"))
        let second = LibrarySpaceContents(store: store, space: space("c", profileID: "p"))
        let unrelated = LibrarySpaceContents(store: store, space: space(sid("b"), profileID: "q"))
        try await CoreBackedStore.waitUntil("the cards' Pins") { first.pins.map(\.id) == [pin] }
        XCTAssertEqual(first.pins.map(\.id), [pin])
        XCTAssertEqual(second.pins.map(\.id), [pin])
        XCTAssertTrue(unrelated.pins.isEmpty)
        let changed = expectation(description: "Both cards receive the persisted title")
        changed.expectedFulfillmentCount = 2
        for contents in [first, second] {
            contents.$pins.filter { $0.first?.title == "Renamed" }.prefix(1)
                .sink { _ in changed.fulfill() }.store(in: &subscriptions)
        }
        try await core.pin(.edit(id: pin, at: nil, PinEdit(title: "Renamed")))
        await fulfillment(of: [changed], timeout: 5)
        let snapshot = first.pins
        await core.close()
        XCTAssertTrue(first.pins.isEmpty)
        XCTAssertTrue(second.pins.isEmpty)
        XCTAssertEqual(snapshot.first?.title, "Renamed")
    }

    func testScopedManagerReusesBookmarkObjectsAndClearsOnClose() async throws {
        let manager = BookmarkManager(store: store, scope: scope(sid("a"), "p"))
        // The manager answers the new folder's ID (the caller no longer names it).
        let folderID = try XCTUnwrap(manager.addFolder(title: "Folder")?.ids.first)
        await settleStore()
        let folder = try XCTUnwrap(manager.bookmark(withGuid: folderID))
        folder.isExpanded = true
        manager.addBookmark(title: "Saved", url: "https://saved.example", to: folder)
        await settleStore()
        XCTAssertTrue(manager.bookmark(withGuid: folderID) === folder)
        XCTAssertTrue(folder.isExpanded)
        XCTAssertEqual(folder.children.first?.title, "Saved")
        let child = try XCTUnwrap(folder.children.first)
        manager.updateBookmark(guid: child.guid, title: "Changed")
        await settleStore()
        XCTAssertTrue(manager.bookmark(withGuid: child.guid) === child)
        XCTAssertEqual(child.title, "Changed")
        XCTAssertTrue(store.storedBookmarks(parentId: nil, profileId: "q", spaceId: sid("b")).isEmpty)
        manager.removeBookmark(child)
        await settleStore()
        XCTAssertNil(manager.bookmark(withGuid: child.guid))
        try await store.closeForAccountDirectoryRemoval()
        XCTAssertNil(manager.localStore)
        XCTAssertTrue(manager.rootFolder.children.isEmpty)
    }

    func testLibraryMoveDetachesBookmarksInEveryMatchingWindow() async throws {
        try await checkLiveBookmarkRemoval(moving: true)
    }

    func testLibraryDeletionClearsBookmarksInEveryMatchingWindow() async throws {
        try await checkLiveBookmarkRemoval(moving: false)
    }

    private func checkLiveBookmarkRemoval(moving: Bool) async throws {
        let layout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        defer { UserDefaults.standard.set(layout, forKey: PhiPreferences.GeneralSettings.layoutModeKey) }
        let contents = LibrarySpaceContents(store: store, space: space(sid("a"), profileID: "p"))
        let folderID = try XCTUnwrap(contents.bookmarkManager.addFolder(title: "Folder")?.ids.first)
        await settleStore()
        let folder = try XCTUnwrap(contents.bookmarkManager.bookmark(withGuid: folderID))
        contents.bookmarkManager.addSplitBookmark(title: "Pair", primaryURL: "https://one.example",
            secondaryURL: "https://two.example", secondaryTitle: "Two", layout: .horizontal, to: folder)
        contents.bookmarkManager.addBookmark(title: "Single", url: "https://single.example", to: folder)
        await settleStore()
        let pairID = try XCTUnwrap(folder.children.first { $0.secondaryUrl != nil }?.guid)
        let singleID = try XCTUnwrap(folder.children.first { $0.secondaryUrl == nil }?.guid)
        let matching = [101, 102].map {
            BrowserState(windowId: -$0, localStore: store, profileId: "p", spaceId: sid("a"))
        }
        let otherSpace = BrowserState(windowId: -103, localStore: store, profileId: "q", spaceId: sid("b"))
        let otherProfile = BrowserState(windowId: -104, localStore: store, profileId: "q", spaceId: sid("a"))
        let otherDirectory = directory.appendingPathComponent("other-store")
        // Another store of the same account (a store identity of its own).
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        let otherStore = LocalStore(account: Account(userID: store.account.userID), storeDirectoryURL: otherDirectory,
                                    presentsCompatibilityAlerts: false)
        let otherAccountState = BrowserState(windowId: -105, localStore: otherStore, profileId: "p", spaceId: sid("a"))
        let unrelated = [otherSpace, otherProfile, otherAccountState]
        await settleStore()
        for state in matching + unrelated {
            state.tabs = [
                Tab(guid: 1, url: "https://one.example", isActive: false, index: 0, title: "One"),
                Tab(guid: 2, url: "https://two.example", isActive: false, index: 1, title: "Two"),
                Tab(guid: 3, url: "https://single.example", isActive: false, index: 2,
                    title: "Single", customGuid: singleID)
            ]
            state.splits = [SplitGroup(id: "pair", tabIds: [1, 2],
                                      layout: .horizontal, fractions: [0.5, 0.5])]
            state.splitBookmarkBindings[pairID] = "pair"
            state.syncAllBookmarksOpenedState()
        }
        for state in matching { XCTAssertTrue(state.normalTabs.isEmpty) }

        LibrarySpaceManagementController.prepareLiveBookmarksForRemoval([folder], scope: contents.scope,
            storeIdentifier: contents.storeIdentifier, states: matching + unrelated, moving: moving)

        for state in matching {
            XCTAssertNil(state.splitBookmarkBindings[pairID])
            XCTAssertNil(state.tabs.first { $0.guid == 3 }?.guidInLocalDB)
            if moving {
                XCTAssertEqual(state.normalTabs.map(\.guid), [1, 2, 3])
                XCTAssertEqual(state.splits.count, 1)
            }
        }
        for state in unrelated {
            XCTAssertEqual(state.splitBookmarkBindings[pairID], "pair")
            XCTAssertEqual(state.tabs.first { $0.guid == 3 }?.guidInLocalDB, singleID)
        }
        if moving {
            _ = await store.bookmarkStore.perform(.moveToSpace(
                ids: [folder.guid], from: BookmarkOwner(profileId: "p", spaceId: sid("a")),
                to: BookmarkDestination(owner: BookmarkOwner(profileId: "q", spaceId: sid("b")), parent: .root),
                index: nil))
        } else {
            contents.bookmarkManager.removeBookmark(folder)
        }
        await settleStore()
        for state in matching {
            XCTAssertNil(state.bookmarkManager.bookmark(withGuid: pairID))
            XCTAssertNil(state.splitBookmarkBindings[pairID])
        }
        XCTAssertEqual(store.storedBookmark(with: pairID)?.spaceId, moving ? sid("b") : nil)
        try await otherStore.closeForAccountDirectoryRemoval()
    }

    func testCardRecreatesContentsAfterProfileChangeWithStableScrollIdentity() async throws {
        let space = space(sid("a"), profileID: "p")
        let contents = LibrarySpaceContents(store: store, space: space)
        let preservedID = try XCTUnwrap(contents.bookmarkManager.addFolder(title: "Preserved")?.ids.first)
        try await core.addPin(url: "https://old.example", title: "Old", profileId: "p", spaceId: sid("a"))
        try await core.addPin(url: "https://new.example", title: "New", profileId: "q", spaceId: sid("b"))
        try await core.addPin(url: "https://second.example", title: "Second", profileId: "q", spaceId: sid("b"))
        await settleStore()
        let state = BrowserState(windowId: -201, localStore: store, profileId: "p", spaceId: sid("a"))
        let library = LibrarySpacesView(browserState: state)
        let host = NSHostingView(rootView: library.card(space, store: store).id(space.spaceId))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        await settleStore()
        let original = try XCTUnwrap(managementController(in: host))
        XCTAssertEqual(original.collectionView(NSCollectionView(), numberOfItemsInSection: 1), 1)

        // Renaming preserves the controller and its selection/expansion state.
        try await core.editSpace(sid("a"), name: "Renamed")
        await settleStore()
        space.update(from: try XCTUnwrap(core.space(sid("a"))))
        host.rootView = library.card(space, store: store).id(space.spaceId)
        host.layoutSubtreeIfNeeded()
        await settleStore()
        XCTAssertTrue(managementController(in: host) === original)

        try await core.rebindSpace(sid("a"), to: "q")
        await settleStore()
        space.update(from: try XCTUnwrap(core.space(sid("a"))))
        host.rootView = library.card(space, store: store).id(space.spaceId)
        host.layoutSubtreeIfNeeded()
        await settleStore()
        let replacement = try XCTUnwrap(managementController(in: host))
        XCTAssertFalse(replacement === original)
        XCTAssertEqual(replacement.outlineView(NSOutlineView(), numberOfChildrenOfItem: nil), 1)
        let folder = try XCTUnwrap(replacement.outlineView(NSOutlineView(), child: 0, ofItem: nil) as? Bookmark)
        XCTAssertEqual(folder.guid, preservedID)
        XCTAssertEqual(folder.profileId, "q")
        XCTAssertEqual(replacement.collectionView(NSCollectionView(), numberOfItemsInSection: 1), 2)
    }

    func testBookmarkEditorsShowOnlyTheirSpaceFoldersAndSelectCurrentParent() async throws {
        let folderA = try await core.addFolder(title: "Folder A", profileId: "p", spaceId: sid("a"))
        let nestedA = try await core.addFolder(title: "Nested A", profileId: "p", spaceId: sid("a"), parent: folderA)
        let folderB = try await core.addFolder(title: "Folder B", profileId: "q", spaceId: sid("b"))
        await settleStore()

        for mode in [EditPinnedTabMode.newBookmark, .bookmark] {
            let host = NSHostingView(rootView: EditPinnedTabView(
                mode: mode, title: "Bookmark", urlString: "https://example.com",
                profileId: "p", spaceId: sid("a"), initialFolderGuid: nestedA
            ))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            await settleStore()
            let picker = try XCTUnwrap(folderPicker(in: host))
            let folderIDs = picker.itemArray.compactMap { $0.representedObject as? String }
            XCTAssertTrue(folderIDs.contains(folderA))
            XCTAssertTrue(folderIDs.contains(nestedA))
            XCTAssertFalse(folderIDs.contains(folderB))
            XCTAssertEqual(picker.selectedItem?.representedObject as? String, nestedA)
        }
    }

    func testPinEditorsDoNotShowBookmarkFolderPicker() async {
        for mode in [EditPinnedTabMode.newPin, .pin] {
            let host = NSHostingView(rootView: EditPinnedTabView(
                mode: mode, title: "Pin", urlString: "https://example.com"
            ))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            XCTAssertNil(folderPicker(in: host))
        }
    }

    private func folderPicker(in view: NSView) -> NSPopUpButton? {
        if let picker = view as? NSPopUpButton { return picker }
        return view.subviews.lazy.compactMap { self.folderPicker(in: $0) }.first
    }

    private func managementController(in view: NSView) -> LibrarySpaceManagementController? {
        if let controller = view.nextResponder as? LibrarySpaceManagementController { return controller }
        return view.subviews.lazy.compactMap { self.managementController(in: $0) }.first
    }

    private func scope(_ space: String, _ profile: String) -> BookmarkManagementScope {
        BookmarkManagementScope(accountId: store.account.userID, profileId: profile, spaceId: space)
    }

    private func settleStore() async {
        await Task.yield()
        // The core's writes, their deliveries and the manager's initial
        // MainActor subscription are asynchronous.
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private func space(_ id: String, profileID: String) -> Space {
        Space(spaceId: id, profileId: profileID, name: id, colorHex: "#123456",
              iconName: "circle", sortOrder: 0, storeIdentifier: store.identifier)
    }
}
