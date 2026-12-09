// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit

/// What a deleted Space is recreated from: its look, theme, URL rules,
/// pinned tabs and bookmarks. Its open tabs are not kept.
struct SpaceSnapshot {
    struct PinnedPage {
        let url: String
        let title: String
    }

    /// The account store the Space lived in; another account never restores it.
    let storeIdentifier: UUID
    let name: String
    let colorHex: String
    let iconName: String
    let profileId: String
    let afterSpaceId: String?
    let theme: SpaceThemeRecords
    let rules: [SpaceRoutingRule]
    let pinnedPages: [PinnedPage]
    let bookmarks: [BookmarkSnapshot]

    @MainActor
    init(space: Space, afterSpaceId: String?, theme: SpaceThemeRecords, rules: [SpaceRoutingRule],
         store: LocalStore) {
        storeIdentifier = store.identifier
        name = space.name
        colorHex = space.colorHex
        iconName = space.iconName
        profileId = space.profileId
        self.afterSpaceId = afterSpaceId
        self.theme = theme
        self.rules = rules
        pinnedPages = Self.pinnedPages(profileId: space.profileId, spaceId: space.spaceId, store: store)
        bookmarks = Self.bookmarks(profileId: space.profileId, spaceId: space.spaceId, store: store)
    }

    /// Pinned tabs belong to a Space only in the Space pinned-tab scope.
    /// Read from the account's Pin facade.
    @MainActor
    private static func pinnedPages(profileId: String, spaceId: String, store: LocalStore) -> [PinnedPage] {
        let list = store.pinStore.pins(at: PinPlace(profileId: profileId, spaceId: spaceId))
        guard list.scope == .space else { return [] }
        return list.rows.map { PinnedPage(url: $0.url, title: $0.title) }
    }

    /// The Space's bookmark tree, read from the account's bookmark facade.
    @MainActor
    private static func bookmarks(profileId: String, spaceId: String, store: LocalStore) -> [BookmarkSnapshot] {
        let owner = BookmarkOwner(profileId: profileId, spaceId: spaceId)
        let scope = BookmarkManagementScope(accountId: store.account.userID, profileId: profileId, spaceId: spaceId)
        let manager = BookmarkManager(store: store, scope: scope, subscribes: false)
        return manager.mappedBookmarks(from: store.bookmarkStore.tree(of: owner)).map(BookmarkSnapshot.init)
    }

    /// Writes the pinned pages and the bookmarks into the recreated Space
    /// through the Pin and bookmark facades. The core made the Space's
    /// bookmark root with the Space.
    @MainActor
    func restoreContents(into spaceId: String, store: LocalStore) {
        let place = PinPlace(profileId: profileId, spaceId: spaceId)
        for page in pinnedPages {
            store.pinStore.submit(.create(PinUnitContent([PinContent(url: page.url, title: page.title)]),
                                          at: place, position: .index(nil)))
        }
        let owner = BookmarkOwner(profileId: profileId, spaceId: spaceId)
        for (index, bookmark) in bookmarks.enumerated() {
            BookmarkPresenceUndoCommand.create(bookmark, parentGuid: nil, index: index,
                                               store: store, owner: owner, history: nil)
        }
    }
}

/// Deleting a Space. Undo creates a new Space from the snapshot, without
/// switching to it; redo deletes that Space again. The entry belongs to the
/// Space the front window shows after the deletion.
@MainActor
final class SpaceDeletionUndoCommand: SpaceUndoCommand {
    private var snapshot: SpaceSnapshot
    /// The recreated Space while the deletion is undone.
    private var spaceId: String?

    init(snapshot: SpaceSnapshot) {
        self.snapshot = snapshot
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.deleteSpace", value: "Delete Space", comment: "Edit menu - Undo/Redo action name after deleting a Space")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let spaceId = await SpaceManager.shared.recreateSpace(from: snapshot) else { return .invalid }
        self.spaceId = spaceId
        return .applied
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let spaceId, let snapshot = SpaceManager.shared.snapshot(ofSpace: spaceId) else { return .invalid }
        self.snapshot = snapshot
        self.spaceId = nil
        SpaceManager.shared.deleteSpace(spaceId: spaceId, recordingUndo: false)
        return .applied
    }
}

extension SpaceUndoCenter {
    func recordSpaceDeletion(_ snapshot: SpaceSnapshot) {
        guard let state = Self.frontBrowserState() else { return }
        record(SpaceDeletionUndoCommand(snapshot: snapshot), in: state)
    }

    /// The state the frontmost browser window shows, which Settings can sit in front of.
    static func frontBrowserState() -> BrowserState? {
        let windows = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 } + NSApp.orderedWindows
        for window in windows {
            guard let state = SpaceSessionControllersManager.shared.findControllerWith(window: window)?.browserState,
                  !state.isKioskWindow, !state.isIncognito,
                  !AgentSpaceManager.shared.isAgentOwned(state.spaceId) else { continue }
            return state
        }
        return nil
    }
}
