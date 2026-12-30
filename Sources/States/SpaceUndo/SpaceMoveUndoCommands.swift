// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Moving open tabs to another Space. Within a profile the tabs keep their
/// ids; across profiles they reopen under new ids that `SpaceUndoCenter.ids`
/// follows. Undo moves them back and the window follows.
@MainActor
final class TabSpaceMoveUndoCommand: SpaceUndoCommand {
    private let tabIds: [Int]
    private let fromSpaceId: String
    private let toSpaceId: String

    init(tabIds: [Int], from fromSpaceId: String, to toSpaceId: String) {
        self.tabIds = tabIds
        self.fromSpaceId = fromSpaceId
        self.toSpaceId = toSpaceId
    }

    var actionName: String {
        tabIds.count == 1
            ? NSLocalizedString("spaceUndo.action.moveTabToSpace", value: "Move Tab to Space", comment: "Edit menu - Undo/Redo action name after moving a tab to another Space")
            : NSLocalizedString("spaceUndo.action.moveTabsToSpace", value: "Move Tabs to Space", comment: "Edit menu - Undo/Redo action name after moving several tabs to another Space")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await move(from: toSpaceId, to: fromSpaceId, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await move(from: fromSpaceId, to: toSpaceId, in: context)
    }

    func landingSpaceId(redo: Bool) -> String? {
        redo ? toSpaceId : fromSpaceId
    }

    private func move(from source: String, to target: String, in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let state = context.browserState, state.spaceId == source else { return .failed }
        guard context.window?.spaceExists(target) == true else { return .invalid }
        let ids = tabIds.compactMap { Int(SpaceUndoCenter.shared.ids.resolve(String($0))) }
        // A split that took in a tab outside the move since would carry it along.
        let tabs = ids.compactMap { id in state.tabs.first { $0.guid == id } }
            .filter { tab in
                state.isMovableToSpaceForUndo(tab)
                    && state.splitGroup(forTabId: tab.guid)?.tabIds.allSatisfy(ids.contains) != false
            }
        guard !tabs.isEmpty else {
            // The last move has not landed yet: try again later.
            let arriving = context.window?.browserState(forSpace: target)?.tabs
                .contains { ids.contains($0.guid) } == true
            return arriving ? .failed : .invalid
        }
        let moved = await withCheckedContinuation { continuation in
            var finished = false
            let finish: (Bool) -> Void = { moved in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: moved)
            }
            guard SpaceManager.shared.moveTabs(tabs, from: state, toSpaceId: target, completion: finish) else {
                finish(false)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.moveTimeout) { finish(false) }
        }
        return moved ? .applied : .failed
    }

    /// How long Undo waits for the window to reach the other Space.
    private static let moveTimeout: TimeInterval = 5
}

/// Moving a tab group to another Space. Within a profile the group keeps its
/// token; across profiles it reopens under a new one that
/// `SpaceUndoCenter.ids` follows. Undo moves it back and the window follows.
@MainActor
final class TabGroupSpaceMoveUndoCommand: SpaceUndoCommand {
    private let token: String
    private let fromSpaceId: String
    private let toSpaceId: String

    init(token: String, from fromSpaceId: String, to toSpaceId: String) {
        self.token = token
        self.fromSpaceId = fromSpaceId
        self.toSpaceId = toSpaceId
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.moveTabGroupToSpace", value: "Move Group to Space", comment: "Edit menu - Undo/Redo action name after moving a tab group to another Space")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await move(from: toSpaceId, to: fromSpaceId, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await move(from: fromSpaceId, to: toSpaceId, in: context)
    }

    func landingSpaceId(redo: Bool) -> String? {
        redo ? toSpaceId : fromSpaceId
    }

    private func move(from source: String, to target: String, in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let state = context.browserState, state.spaceId == source else { return .failed }
        guard context.window?.spaceExists(target) == true else { return .invalid }
        let token = SpaceUndoCenter.shared.ids.resolve(token)
        guard state.groups[token] != nil else {
            // The last move has not landed yet: try again later.
            let arriving = context.window?.browserState(forSpace: target)?.groups[token] != nil
            return arriving ? .failed : .invalid
        }
        let moved = await withCheckedContinuation { continuation in
            var finished = false
            let finish: (Bool) -> Void = { moved in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: moved)
            }
            guard SpaceManager.shared.moveTabGroup(token, from: state, toSpaceId: target, completion: finish) else {
                finish(false)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.moveTimeout) { finish(false) }
        }
        return moved ? .applied : .failed
    }

    /// How long Undo waits for the window to reach the other Space.
    private static let moveTimeout: TimeInterval = 5
}

/// Moving bookmarks to another Space of the same profile. They keep their
/// guids; undo puts each one back in its folder and place.
@MainActor
final class BookmarkSpaceMoveUndoCommand: SpaceUndoCommand {
    struct Place {
        let guid: String
        let parentGuid: String?
        let index: Int?
    }

    private let places: [Place]
    private let fromSpaceId: String
    private let toSpaceId: String
    private let profileId: String
    private let targetParentId: String?
    private let destinationIndex: Int?
    /// Whether the command takes the window along: the move switched it to
    /// the target Space, and no tab move of the same gesture does that.
    private let switchesWindow: Bool

    init(roots: [Bookmark], in state: BrowserState, to toSpaceId: String,
         targetParentId: String?, destinationIndex: Int?, switchesWindow: Bool) {
        let root = state.bookmarkManager.rootFolder
        places = roots.map { bookmark in
            let place = bookmarkPlace(of: bookmark, root: root)
            return Place(guid: bookmark.guid, parentGuid: place.parentGuid, index: place.index)
        }
        fromSpaceId = state.spaceId
        self.toSpaceId = toSpaceId
        profileId = state.profileId
        self.targetParentId = targetParentId
        self.destinationIndex = destinationIndex
        self.switchesWindow = switchesWindow
    }

    var actionName: String {
        places.count == 1
            ? NSLocalizedString("spaceUndo.action.moveBookmarkToSpace", value: "Move Bookmark to Space", comment: "Edit menu - Undo/Redo action name after moving a bookmark or folder to another Space")
            : NSLocalizedString("spaceUndo.action.moveBookmarksToSpace", value: "Move Bookmarks to Space", comment: "Edit menu - Undo/Redo action name after moving several bookmarks to another Space")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let store = context.browserState?.localStore else { return .failed }
        guard context.window?.spaceExists(fromSpaceId) == true else { return .invalid }
        let ids = SpaceUndoCenter.shared.ids
        let current = places.map { place in
            Place(guid: ids.resolve(place.guid), parentGuid: place.parentGuid.map(ids.resolve), index: place.index)
        }
        let bookmarks = store.bookmarkStore
        let movable = current.filter { bookmarks.record(id: $0.guid)?.owner.spaceId == toSpaceId }
        guard !movable.isEmpty else { return .invalid }
        // Lowest index first, so every bookmark lands back in its own slot.
        var last: BookmarkWriteTicket?
        for place in movable.sorted(by: { ($0.index ?? .max) < ($1.index ?? .max) }) {
            let parentGuid = place.parentGuid.flatMap { guid in
                bookmarks.record(id: guid)?.owner.spaceId == fromSpaceId ? guid : nil
            }
            last = bookmarks.submit(.moveToSpace(
                ids: [place.guid], from: owner(toSpaceId),
                to: BookmarkDestination(owner: owner(fromSpaceId),
                                        parent: BookmarkParent.resolve(parentGuid, storeRootId: nil)),
                index: parentGuid == place.parentGuid ? place.index : nil))
        }
        // The next undo or redo reads where the bookmarks are from the store.
        _ = await last?.answer()
        if switchesWindow { await show(fromSpaceId, in: context) }
        return .applied
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let store = context.browserState?.localStore else { return .failed }
        guard context.window?.spaceExists(toSpaceId) == true else { return .invalid }
        let ids = SpaceUndoCenter.shared.ids
        let current = places.map { ids.resolve($0.guid) }
        let bookmarks = store.bookmarkStore
        let guids = current.filter { bookmarks.record(id: $0)?.owner.spaceId == fromSpaceId }
        guard !guids.isEmpty else { return .invalid }
        let parentId = targetParentId.map(ids.resolve).flatMap {
            bookmarks.record(id: $0)?.owner.spaceId == toSpaceId ? $0 : nil
        }
        _ = await bookmarks.perform(.moveToSpace(
            ids: guids, from: owner(fromSpaceId),
            to: BookmarkDestination(owner: owner(toSpaceId),
                                    parent: BookmarkParent.resolve(parentId, storeRootId: nil)),
            index: parentId == targetParentId ? destinationIndex : nil))
        if switchesWindow { await show(toSpaceId, in: context) }
        return .applied
    }

    private func owner(_ spaceId: String) -> BookmarkOwner {
        BookmarkOwner(profileId: profileId, spaceId: spaceId)
    }

    func landingSpaceId(redo: Bool) -> String? {
        guard switchesWindow else { return nil }
        return redo ? toSpaceId : fromSpaceId
    }

    private func show(_ spaceId: String, in context: SpaceUndoContext) async {
        guard let window = context.window, window.shownSpaceId != spaceId else { return }
        _ = await window.show(spaceId: spaceId)
    }
}

@MainActor
extension BrowserState {
    /// An ordinary open tab that a Space move carries as itself.
    func isMovableToSpaceForUndo(_ tab: Tab) -> Bool {
        !tab.isPinned && splitGroup(forTabId: tab.guid)?.isPinned != true
            && (tab.guidInLocalDB?.isEmpty != false || Self.isPeekOpenerGuid(tab.guidInLocalDB))
    }

    private func isUserSpace(_ spaceId: String) -> Bool {
        SpaceManager.shared.userSpaces.contains { $0.spaceId == spaceId && !$0.isAnyAgentSpace }
    }

    private func isSameProfileSpace(_ spaceId: String) -> Bool {
        !isIncognito && SpaceManager.shared.spaces.first { $0.spaceId == spaceId }?.profileId == profileId
    }

    /// The Undo step for moving `tabs` to `targetSpaceId`, or nil when the
    /// move is not undoable as a whole. Make it before the tabs move.
    func tabSpaceMoveUndo(_ tabs: [Tab], to targetSpaceId: String) -> SpaceUndoCommand? {
        guard recordsSpaceUndo, !tabs.isEmpty, isUserSpace(targetSpaceId),
              tabs.allSatisfy(isMovableToSpaceForUndo) else { return nil }
        return TabSpaceMoveUndoCommand(tabIds: tabs.map(\.guid), from: spaceId, to: targetSpaceId)
    }

    /// The Undo step for moving the tab group `token` to `targetSpaceId`, or
    /// nil when the move is not undoable.
    func tabGroupSpaceMoveUndo(_ token: String, to targetSpaceId: String) -> SpaceUndoCommand? {
        guard recordsSpaceUndo, groups[token] != nil, isUserSpace(targetSpaceId) else { return nil }
        return TabGroupSpaceMoveUndoCommand(token: token, from: spaceId, to: targetSpaceId)
    }

    /// The Undo step for moving the bookmarks under `roots` to
    /// `targetSpaceId`. Make it while they are still in place.
    func bookmarkSpaceMoveUndo(roots: [Bookmark], to targetSpaceId: String, targetParentId: String? = nil,
                               destinationIndex: Int? = nil, switchesWindow: Bool) -> SpaceUndoCommand? {
        guard recordsSpaceUndo, !roots.isEmpty, isSameProfileSpace(targetSpaceId) else { return nil }
        return BookmarkSpaceMoveUndoCommand(roots: roots, in: self, to: targetSpaceId, targetParentId: targetParentId,
                                            destinationIndex: destinationIndex, switchesWindow: switchesWindow)
    }

    /// Records the steps of a Space move that happened, as one entry of
    /// `spaceId`: the target Space when the move shows it.
    func recordSpaceMove(_ steps: [SpaceUndoCommand?], spaceId: String) {
        let steps = steps.compactMap { $0 }
        guard !steps.isEmpty else { return }
        undoGesture(TabMoveActionName.moveToSpace) {
            for step in steps { SpaceUndoCenter.shared.record(step, in: self, spaceId: spaceId) }
        }
    }
}
