// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Pinning or unpinning one live tab; one undoes the other. A re-pin makes a
/// new pinned record, the same as pinning by hand.
/// The address, title and icon a pinned record saves, which can differ from
/// the page the tab shows now.
struct PinnedRecordFields {
    let guid: String?
    let url: String?
    let title: String
    let icon: String?

    init(_ record: Tab) {
        guid = record.guidInLocalDB
        url = record.url
        title = record.storedTitle ?? record.title
        icon = record.customIcon
    }
}

@MainActor
final class PinUndoCommand: SpaceUndoCommand {
    enum Change {
        case pinned
        case unpinned
    }

    let change: Change
    private let tabId: Int
    /// The pinned record the pin sits after; `pinnedIndex` is the fallback
    /// when that record is gone.
    private let pinnedAnchorGuid: String?
    private let pinnedIndex: Int
    private let normalIndex: Int
    private let record: PinnedRecordFields?
    /// The pin's record. A re-pin makes a new one, and older entries such as
    /// a reorder follow it through an alias.
    private var recordGuid: String?

    init(change: Change, tabId: Int, recordGuid: String?, pinnedAnchorGuid: String?, pinnedIndex: Int,
         normalIndex: Int, record: PinnedRecordFields?) {
        self.change = change
        self.record = record
        self.recordGuid = recordGuid
        self.tabId = tabId
        self.pinnedAnchorGuid = pinnedAnchorGuid
        self.pinnedIndex = pinnedIndex
        self.normalIndex = normalIndex
    }

    var actionName: String {
        switch change {
        case .pinned:
            return NSLocalizedString("spaceUndo.action.pinTab", value: "Pin Tab", comment: "Edit menu - Undo/Redo action name after pinning a tab")
        case .unpinned:
            return NSLocalizedString("spaceUndo.action.unpinTab", value: "Unpin Tab", comment: "Edit menu - Undo/Redo action name after unpinning a tab")
        }
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .pinned ? unpin(in: context) : pin(in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .pinned ? pin(in: context) : unpin(in: context)
    }

    private func liveTab(in context: SpaceUndoContext) -> (BrowserState, Tab)? {
        guard let state = context.browserState,
              let id = Int(SpaceUndoCenter.shared.ids.resolve(String(tabId))),
              let tab = state.tabs.first(where: { $0.guid == id }),
              state.splitGroup(forTabId: id) == nil else { return nil }
        return (state, tab)
    }

    private func pin(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let (state, tab) = liveTab(in: context), !state.isPinnedRecordTab(tab) else { return .invalid }
        state.detachNormalTabFromGroupForPinning(tab)
        guard let newGuid = state.moveNormalTabToPinned(
            tab, after: state.pinnedAnchorForUndo(pinnedAnchorGuid, index: pinnedIndex),
            selectAfterMove: tab.isActive, record: record) else {
            return .failed
        }
        if let recordGuid {
            SpaceUndoCenter.shared.ids.alias(recordGuid, to: newGuid)
        }
        recordGuid = newGuid
        tab.isPinned = true
        state.updateNormalTabs()
        return .applied
    }

    private func unpin(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let (state, tab) = liveTab(in: context) else { return .invalid }
        guard state.isPinnedRecordTab(tab), let guid = tab.guidInLocalDB else {
            // Bound to its new record, which is not listed yet: try again later.
            let pending = recordGuid.map { SpaceUndoCenter.shared.ids.resolve($0) }
            return pending != nil && tab.guidInLocalDB == pending ? .failed : .invalid
        }
        recordGuid = guid
        state.movePinnedTabOut(pinnedGuid: guid, to: min(normalIndex, state.normalTabOrderCount),
                               selectAfterMove: tab.isActive)
        return .applied
    }
}

struct PendingClosedPinUnpin {
    let url: String
    let icon: String?
    let recordsUndo: Bool
    let pinnedAnchorGuid: String?
    let pinnedIndex: Int
    let normalIndex: Int
    let record: PinnedRecordFields
    let existingTabIds: Set<Int>
}

/// Reordering one pinned tab or pinned split. Undo and redo both move the
/// pin back to the index it was taken from, and remember where it was for
/// the next move. A split is addressed by its first record.
@MainActor
final class PinnedMoveUndoCommand: SpaceUndoCommand {
    private let pinnedGuid: String
    private var index: Int

    init(pinnedGuid: String, from index: Int) {
        self.pinnedGuid = pinnedGuid
        self.index = index
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.movePinnedTab", value: "Move Pinned Tab", comment: "Edit menu - Undo/Redo action name after reordering a pinned tab")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        moveBack(in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        moveBack(in: context)
    }

    private func moveBack(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let guid = SpaceUndoCenter.shared.ids.resolve(pinnedGuid)
        guard let current = state.pinnedTabs.firstIndex(where: { $0.guidInLocalDB == guid }) else {
            return .invalid
        }
        let record = state.pinnedTabs[current]
        let span = state.pinnedSplitDBGuids(forPinnedTab: record)?.count ?? 1
        let target = max(0, min(index, state.pinnedTabs.count - span))
        // `movePinnedTab` takes an index into the list that still holds the pin.
        state.movePinnedTab(tab: record, to: target > current ? target + span : target, selectAfterMove: false)
        index = current
        return .applied
    }
}

@MainActor
extension BrowserState {
    /// The live tab of a current pinned record.
    func isPinnedRecordTab(_ tab: Tab) -> Bool {
        guard let guid = tab.guidInLocalDB else { return false }
        return pinnedTabs.contains { $0.guidInLocalDB == guid }
    }

    /// Records pinning `tab` as the new record `guid` after `anchorGuid`.
    func recordPin(of tab: Tab, as guid: String, after anchorGuid: String?) {
        guard recordsSpaceUndo, splitGroup(forTabId: tab.guid) == nil else { return }
        let pinnedIndex = anchorGuid.flatMap { anchor in
            pinnedTabs.firstIndex { $0.guidInLocalDB == anchor }.map { $0 + 1 }
        } ?? 0
        SpaceUndoCenter.shared.record(
            PinUndoCommand(change: .pinned, tabId: tab.guid, recordGuid: guid, pinnedAnchorGuid: anchorGuid,
                           pinnedIndex: pinnedIndex,
                           normalIndex: tabListIndexForUndo(of: tab.guid), record: nil),
            in: self)
    }

    /// Records unpinning the live tab of `record` into the tab list at `normalIndex`.
    func recordUnpin(of tab: Tab, record: Tab?, normalIndex: Int) {
        guard recordsSpaceUndo, splitGroup(forTabId: tab.guid) == nil else { return }
        let place = pinnedPlace(of: record ?? tab)
        SpaceUndoCenter.shared.record(
            PinUndoCommand(change: .unpinned, tabId: tab.guid, recordGuid: record?.guidInLocalDB ?? tab.guidInLocalDB,
                           pinnedAnchorGuid: place.anchorGuid,
                           pinnedIndex: place.index, normalIndex: normalIndex,
                           record: record.map(PinnedRecordFields.init)),
            in: self)
    }

    private func pinnedPlace(of record: Tab) -> (anchorGuid: String?, index: Int) {
        let guid = record.guidInLocalDB
        guard let index = pinnedTabs.firstIndex(where: { $0 === record || (guid != nil && $0.guidInLocalDB == guid) }) else {
            return (pinnedTabs.last?.guidInLocalDB, pinnedTabs.count)
        }
        return (index > 0 ? pinnedTabs[index - 1].guidInLocalDB : nil, index)
    }

    /// The tab the unpin opens takes the pin's icon.
    func expectClosedPinUnpin(_ record: Tab, normalIndex: Int) {
        guard recordsSpaceUndo || record.customIcon != nil, let url = record.url else { return }
        let place = pinnedPlace(of: record)
        pendingClosedPinUnpin = PendingClosedPinUnpin(
            url: url, icon: record.customIcon, recordsUndo: recordsSpaceUndo,
            pinnedAnchorGuid: place.anchorGuid, pinnedIndex: place.index,
            normalIndex: normalIndex, record: PinnedRecordFields(record), existingTabIds: Set(tabs.map(\.guid)))
    }

    /// Gives the tab a closed pin's unpin opened the pin's icon, and records
    /// the unpin as an unpin of that tab.
    func recordClosedPinUnpin(ifOpenedAs tab: Tab) {
        guard let pending = pendingClosedPinUnpin, !pending.existingTabIds.contains(tab.guid),
              let url = tab.url, URLProcessor.areEquivalentForOriginNavigation(url, pending.url) else { return }
        pendingClosedPinUnpin = nil
        if let icon = pending.icon {
            tab.customIcon = icon
        }
        guard pending.recordsUndo else { return }
        SpaceUndoCenter.shared.record(
            PinUndoCommand(change: .unpinned, tabId: tab.guid, recordGuid: pending.record.guid,
                           pinnedAnchorGuid: pending.pinnedAnchorGuid,
                           pinnedIndex: pending.pinnedIndex, normalIndex: pending.normalIndex,
                           record: pending.record),
            in: self)
    }

    func recordPinnedMove(pinnedGuid: String, from index: Int) {
        guard recordsSpaceUndo else { return }
        SpaceUndoCenter.shared.record(PinnedMoveUndoCommand(pinnedGuid: pinnedGuid, from: index), in: self)
    }
}
