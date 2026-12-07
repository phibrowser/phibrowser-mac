// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Pinning or unpinning a live split as one unit; one undoes the other. A
/// re-pin makes new pinned records, and older entries follow them through
/// aliases.
@MainActor
final class SplitPinUndoCommand: SpaceUndoCommand {
    enum Change {
        case pinned
        case unpinned
    }

    let change: Change
    private let paneIds: [Int]
    /// The pinned record of each pane, in `paneIds` order.
    private var recordGuids: [String]
    /// The pinned record the split sits after; `pinnedIndex` is the fallback
    /// when that record is gone.
    private let pinnedAnchorGuid: String?
    private let pinnedIndex: Int
    private let normalIndex: Int

    init(change: Change, paneIds: [Int], recordGuids: [String], pinnedAnchorGuid: String?, pinnedIndex: Int,
         normalIndex: Int) {
        self.change = change
        self.paneIds = paneIds
        self.recordGuids = recordGuids
        self.pinnedAnchorGuid = pinnedAnchorGuid
        self.pinnedIndex = pinnedIndex
        self.normalIndex = normalIndex
    }

    var actionName: String {
        switch change {
        case .pinned:
            return NSLocalizedString("spaceUndo.action.pinSplit", value: "Pin Split", comment: "Edit menu - Undo/Redo action name after pinning a split")
        case .unpinned:
            return NSLocalizedString("spaceUndo.action.unpinSplit", value: "Unpin Split", comment: "Edit menu - Undo/Redo action name after unpinning a split")
        }
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .pinned ? unpin(in: context) : pin(in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .pinned ? pin(in: context) : unpin(in: context)
    }

    private func pin(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        guard let split = state.liveSplitForUndo(paneIds), !split.isPinned,
              !state.splitBookmarkBindings.values.contains(split.id),
              let pinned = state.pinSplit(split.id, afterPinnedGuid: state.pinnedAnchorForUndo(pinnedAnchorGuid,
                                                                                                  index: pinnedIndex))
        else { return .invalid }
        // `pinSplit` returns the new records in `split.tabIds` order.
        let ids = SpaceUndoCenter.shared.ids
        let byPane = Dictionary(uniqueKeysWithValues: zip(split.tabIds, pinned))
        let resolvedPanes = paneIds.map { Int(ids.resolve(String($0))) ?? $0 }
        for (old, pane) in zip(recordGuids, resolvedPanes) {
            if let new = byPane[pane] { ids.alias(old, to: new) }
        }
        recordGuids = resolvedPanes.compactMap { byPane[$0] }
        return .applied
    }

    private func unpin(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        guard let split = state.liveSplitForUndo(paneIds), split.isPinned else { return .invalid }
        let guids = recordGuids.map(SpaceUndoCenter.shared.ids.resolve)
        guard guids.allSatisfy({ guid in state.pinnedTabs.contains { $0.guidInLocalDB == guid } }) else {
            // Written but not listed yet: try again later.
            return guids.allSatisfy { state.localStore.isWritten($0, inSpace: state.spaceId) } ? .failed : .invalid
        }
        recordGuids = guids
        state.unpinSplitPanesIntoNormalList(dbGuids: guids, insertIndex: min(normalIndex, state.normalTabOrderCount))
        return .applied
    }
}

/// A live split moving between the tab list and a split bookmark it is
/// bound to. The bookmark itself is another step of the same gesture.
@MainActor
final class SplitBookmarkBindingUndoCommand: SpaceUndoCommand {
    enum Place: Equatable {
        /// The index among the tabs listed in the tab list.
        case tabList(index: Int)
        case bookmark(guid: String)
    }

    private let paneIds: [Int]
    private let from: Place
    private let to: Place

    init(paneIds: [Int], from: Place, to: Place) {
        self.paneIds = paneIds
        self.from = from
        self.to = to
    }

    var actionName: String {
        if case .tabList = to { return TabMoveActionName.moveToTabs }
        return TabMoveActionName.moveToBookmarks
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        move(to: from, from: to, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        move(to: to, from: from, in: context)
    }

    private func move(to target: Place, from current: Place, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let ids = SpaceUndoCenter.shared.ids
        guard let split = state.liveSplitForUndo(paneIds), !split.isPinned else { return .invalid }
        let boundGuid = state.splitBookmarkBindings.first { $0.value == split.id }?.key
        switch current {
        case .tabList:
            guard boundGuid == nil else { return .invalid }
        case .bookmark(let guid):
            guard boundGuid == ids.resolve(guid) else { return .invalid }
        }
        switch target {
        case .tabList(let index):
            guard let boundGuid else { return .invalid }
            state.unbindSplitBookmarkForUndo(boundGuid, split: split, at: index)
        case .bookmark(let guid):
            // The bookmark may still be in flight from this gesture's
            // re-creation; the drag binds before it lands too.
            let guid = ids.resolve(guid)
            guard state.splitBookmarkBindings[guid] == nil else { return .invalid }
            state.bindSplitForUndo(split.id, toBookmark: guid)
        }
        return .applied
    }
}

@MainActor
extension BrowserState {
    /// The live split made of `paneIds` (resolved through the Undo id map).
    func liveSplitForUndo(_ paneIds: [Int]) -> SplitGroup? {
        let ids = SpaceUndoCenter.shared.ids
        let panes = paneIds.map { Int(ids.resolve(String($0))) ?? $0 }
        guard let first = panes.first, let split = splitGroup(forTabId: first),
              Set(split.tabIds) == Set(panes),
              panes.allSatisfy({ pane in tabs.contains { $0.guid == pane } }) else { return nil }
        return split
    }

    func bindSplitForUndo(_ splitId: String, toBookmark guid: String) {
        splitBookmarkBindings[guid] = splitId
        updateNormalTabs()
        syncSplitBookmarkOpenedState(bookmarkGuid: guid)
    }

    func unbindSplitBookmarkForUndo(_ guid: String, split: SplitGroup, at index: Int) {
        splitBookmarkBindings.removeValue(forKey: guid)
        for (offset, tabId) in split.tabIds.enumerated() {
            insertIntoNormalTabOrder(tabGuid: tabId, at: index + offset, syncChromiumOrder: false)
        }
        syncNormalTabsRelativeOrderToChromium(tabIds: split.tabIds)
        syncSplitBookmarkOpenedState(bookmarkGuid: guid)
    }

    /// Records pinning `split` as `recordGuids` (in `split.tabIds` order)
    /// after the pinned record `anchorGuid`; its first pane sat at
    /// `normalIndex` in the tab list.
    func recordSplitPin(_ split: SplitGroup, as recordGuids: [String], after anchorGuid: String?, normalIndex: Int) {
        guard recordsSpaceUndo, recordGuids.count == split.tabIds.count else { return }
        let pinnedIndex = anchorGuid.flatMap { anchor in
            pinnedTabs.firstIndex { $0.guidInLocalDB == anchor }.map { $0 + 1 }
        } ?? 0
        SpaceUndoCenter.shared.record(
            SplitPinUndoCommand(change: .pinned, paneIds: split.tabIds, recordGuids: recordGuids,
                                pinnedAnchorGuid: anchorGuid, pinnedIndex: pinnedIndex, normalIndex: normalIndex),
            in: self)
    }

    /// Records unpinning the live pinned split `split` into the tab list at
    /// `normalIndex`. Call while its records are still listed.
    func recordSplitUnpin(_ split: SplitGroup, normalIndex: Int) {
        guard recordsSpaceUndo else { return }
        let recordGuids = split.tabIds.compactMap { id in tabs.first { $0.guid == id }?.guidInLocalDB }
        guard recordGuids.count == split.tabIds.count else { return }
        let first = pinnedTabs.firstIndex { $0.guidInLocalDB.map(recordGuids.contains) == true }
        SpaceUndoCenter.shared.record(
            SplitPinUndoCommand(change: .unpinned, paneIds: split.tabIds, recordGuids: recordGuids,
                                pinnedAnchorGuid: first.flatMap { $0 > 0 ? pinnedTabs[$0 - 1].guidInLocalDB : nil },
                                pinnedIndex: first ?? pinnedTabs.count, normalIndex: normalIndex),
            in: self)
    }

    func recordSplitBinding(_ split: SplitGroup, from: SplitBookmarkBindingUndoCommand.Place,
                            to: SplitBookmarkBindingUndoCommand.Place) {
        guard recordsSpaceUndo else { return }
        SpaceUndoCenter.shared.record(SplitBookmarkBindingUndoCommand(paneIds: split.tabIds, from: from, to: to),
                                      in: self)
    }
}
