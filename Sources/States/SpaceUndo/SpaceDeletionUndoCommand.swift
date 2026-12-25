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

/// Undo shows the recreated Space in the window that invoked it. Redo deletes
/// that Space and leaves the next Undo in the Space the window retreated to.
@MainActor
final class SpaceDeletionUndoCommand: SpaceUndoCommand {
    private weak var manager: SpaceManager?
    private var snapshot: SpaceSnapshot
    /// The recreated Space while the deletion is undone.
    private var spaceId: String?
    private var retreatSpaceId: String?

    init(snapshot: SpaceSnapshot, manager: SpaceManager = .shared) {
        self.snapshot = snapshot
        self.manager = manager
    }

    var restoredSpace: Space? {
        guard let spaceId, let manager, manager.acceptsStoreAction(from: snapshot.storeIdentifier) else { return nil }
        return manager.userSpaces.first { $0.spaceId == spaceId }
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.deleteSpace", value: "Delete Space", comment: "Edit menu - Undo/Redo action name after deleting a Space")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let spaceId = await manager?.recreateSpace(from: snapshot) else { return .invalid }
        self.spaceId = spaceId
        // The Space already exists. Retrying Undo on a failed switch would duplicate it.
        _ = await context.window?.show(spaceId: spaceId)
        return .applied
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let manager, let spaceId, manager.acceptsStoreAction(from: snapshot.storeIdentifier),
              let current = manager.snapshot(ofSpace: spaceId) else { return .invalid }
        let deleted = await withCheckedContinuation { continuation in
            manager.deleteSpace(spaceId: spaceId, expectedStoreIdentifier: current.storeIdentifier,
                                recordingUndo: false) { committed in
                continuation.resume(returning: committed)
            }
        }
        guard deleted else { return .failed }
        snapshot = current
        self.spaceId = nil
        retreatSpaceId = context.window?.shownSpaceId
        return .applied
    }

    func landingSpaceId(redo: Bool) -> String? {
        redo ? retreatSpaceId : spaceId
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
            guard let state = BrowserWindowControllersManager.shared.findControllerWith(window: window)?.browserState,
                  !state.isKioskWindow, !state.isIncognito,
                  !AgentSpaceManager.shared.isAgentOwned(state.spaceId) else { continue }
            return state
        }
        return nil
    }
}
