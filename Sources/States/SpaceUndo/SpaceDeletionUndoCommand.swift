// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import SwiftData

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
    @MainActor
    private static func pinnedPages(profileId: String, spaceId: String, store: LocalStore) -> [PinnedPage] {
        guard store.pinnedTabScope() == .space, let context = store.mainContext,
              let rows = try? store.pinnedTabs(profileId: profileId, spaceId: spaceId, scope: .space, in: context) else {
            return []
        }
        return rows.map { PinnedPage(url: $0.url.absoluteString, title: $0.overrideTitle ?? $0.title) }
    }

    @MainActor
    private static func bookmarks(profileId: String, spaceId: String, store: LocalStore) -> [BookmarkSnapshot] {
        guard let context = store.mainContext else { return [] }
        let bookmarkRaw = TabDataType.bookmark.rawValue
        let folderRaw = TabDataType.bookmarkFolder.rawValue
        let descriptor = FetchDescriptor<TabDataModel>(
            predicate: #Predicate {
                ($0.type == bookmarkRaw || $0.type == folderRaw)
                    && $0.profile?.profileId == profileId
                    && $0.spaceId == spaceId
            },
            sortBy: [SortDescriptor(\.createdDate)])
        guard let rows = try? context.fetch(descriptor) else { return [] }
        let scope = BookmarkManagementScope(accountId: store.account.userID, profileId: profileId, spaceId: spaceId)
        let manager = BookmarkManager(store: store, scope: scope, subscribes: false)
        return manager.mappedModels(from: rows).map(BookmarkSnapshot.init)
    }

    @MainActor
    func restoreContents(into spaceId: String, store: LocalStore) {
        for (index, page) in pinnedPages.enumerated() {
            store.createPinnedTab(guid: UUID().uuidString, url: page.url, title: page.title,
                                  profileId: profileId, spaceId: spaceId, index: index)
        }
        store.createDefaultRootDir(profileId: profileId, spaceId: spaceId)
        for (index, bookmark) in bookmarks.enumerated() {
            BookmarkPresenceUndoCommand.create(bookmark, guid: UUID().uuidString, parentGuid: nil, index: index,
                                               store: store, profileId: profileId, spaceId: spaceId, history: nil)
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
        guard let spaceId = SpaceManager.shared.recreateSpace(from: snapshot) else { return .invalid }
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
            guard let state = BrowserWindowControllersManager.shared.findControllerWith(window: window)?.browserState,
                  !state.isKioskWindow, !state.isIncognito,
                  !AgentSpaceManager.shared.isAgentOwned(state.spaceId) else { continue }
            return state
        }
        return nil
    }
}
