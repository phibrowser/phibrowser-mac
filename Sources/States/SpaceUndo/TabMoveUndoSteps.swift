// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Steps that make up moving a page between the tab list, the pinned tabs
/// and the bookmarks. A move records them inside one gesture; each step only
/// knows how to take back its own part.
enum TabMoveActionName {
    static var addBookmarks: String {
        NSLocalizedString("spaceUndo.action.addBookmarks", value: "Add Bookmarks", comment: "Edit menu - Undo/Redo action name after bookmarking several selected tabs and bookmarks at once")
    }

    static var pinTabs: String {
        NSLocalizedString("spaceUndo.action.pinTabs", value: "Pin Tabs", comment: "Edit menu - Undo/Redo action name after pinning several tabs at once")
    }

    static var moveToPinnedTabs: String {
        NSLocalizedString("spaceUndo.action.moveToPinnedTabs", value: "Move to Pinned Tabs", comment: "Edit menu - Undo/Redo action name after moving bookmarks or tabs into the pinned tabs")
    }

    static var moveToBookmarks: String {
        NSLocalizedString("spaceUndo.action.moveToBookmarks", value: "Move to Bookmarks", comment: "Edit menu - Undo/Redo action name after moving tabs, pinned tabs or a tab group into bookmarks")
    }

    static var moveToSpace: String {
        NSLocalizedString("spaceUndo.action.moveToSpace", value: "Move to Space", comment: "Edit menu - Undo/Redo action name after moving selected tabs and bookmarks to another Space")
    }

    static var moveToTabs: String {
        NSLocalizedString("spaceUndo.action.moveToTabs", value: "Move to Tabs", comment: "Edit menu - Undo/Redo action name after moving a bookmark into the tab list")
    }
}

/// A live tab changing what it belongs to: the tab list, a pinned record or
/// a bookmark. The records themselves are other steps of the same gesture.
@MainActor
final class TabBindingUndoCommand: SpaceUndoCommand {
    enum Place: Equatable {
        /// The index among the tabs listed in the tab list.
        case tabList(index: Int)
        case pinned(guid: String)
        case bookmark(guid: String)
    }

    private let tabId: Int
    private let from: Place
    private let to: Place
    private let spaceId: String

    init(tabId: Int, from: Place, to: Place, spaceId: String) {
        self.tabId = tabId
        self.from = from
        self.to = to
        self.spaceId = spaceId
    }

    var actionName: String {
        switch to {
        case .tabList: return TabMoveActionName.moveToTabs
        case .pinned: return TabMoveActionName.moveToPinnedTabs
        case .bookmark: return TabMoveActionName.moveToBookmarks
        }
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        move(to: from, from: to, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        move(to: to, from: from, in: context)
    }

    private func move(to target: Place, from current: Place, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let history = SpaceUndoCenter.shared.ids
        guard let id = Int(history.resolve(String(tabId))),
              let tab = state.tabs.first(where: { $0.guid == id }),
              state.splitGroup(forTabId: id) == nil,
              Self.tab(tab, isAt: resolved(current, in: history), in: state) else { return .invalid }
        state.rebindTabForUndo(tab, to: resolved(target, in: history))
        return .applied
    }

    private func resolved(_ place: Place, in history: UndoIdMap) -> Place {
        switch place {
        case .tabList: return place
        case .pinned(let guid): return .pinned(guid: history.resolve(guid))
        case .bookmark(let guid): return .bookmark(guid: history.resolve(guid))
        }
    }

    private static func tab(_ tab: Tab, isAt place: Place, in state: BrowserState) -> Bool {
        switch place {
        case .tabList:
            return !tab.isPinned
                && (tab.guidInLocalDB?.isEmpty != false || BrowserState.isPeekOpenerGuid(tab.guidInLocalDB))
        case .pinned(let guid), .bookmark(let guid):
            return tab.guidInLocalDB == guid
        }
    }
}

/// Creating or removing one pinned record as part of a move. Pinning or
/// unpinning a live tab on its own is `PinUndoCommand`.
@MainActor
final class PinnedPresenceUndoCommand: SpaceUndoCommand {
    enum Change {
        case added
        case removed
    }

    let change: Change
    private var guid: String
    /// The record it sat after, or nil at the front; `index` is the fallback
    /// when that record is gone.
    private let anchorGuid: String?
    private let index: Int
    private var fields: PinnedRecordFields?
    private let spaceId: String

    /// A record about to be created after `anchorGuid`.
    init(addedGuid guid: String, after anchorGuid: String?, in state: BrowserState) {
        change = .added
        self.guid = guid
        self.anchorGuid = anchorGuid
        index = anchorGuid.flatMap { anchor in
            state.pinnedTabs.firstIndex { $0.guidInLocalDB == anchor }.map { $0 + 1 }
        } ?? 0
        spaceId = state.spaceId
    }

    /// A record about to be removed, captured while it is still listed.
    init(removing record: Tab, in state: BrowserState) {
        change = .removed
        guid = record.guidInLocalDB ?? ""
        index = state.pinnedTabs.firstIndex { $0 === record } ?? state.pinnedTabs.count
        anchorGuid = index > 0 ? state.pinnedTabs[index - 1].guidInLocalDB : nil
        fields = PinnedRecordFields(record)
        spaceId = state.spaceId
    }

    var actionName: String {
        change == .added ? TabMoveActionName.moveToPinnedTabs : TabMoveActionName.moveToBookmarks
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .added ? remove(in: context) : create(in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .added ? create(in: context) : remove(in: context)
    }

    private func remove(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let guid = SpaceUndoCenter.shared.ids.resolve(self.guid)
        guard let record = state.pinnedTabs.first(where: { $0.guidInLocalDB == guid }) else {
            // Written but not listed yet: try again later.
            return state.localStore.isWritten(guid, inSpace: state.spaceId) ? .failed : .invalid
        }
        // A live tab still on the record would lose its pin with it.
        guard !state.tabs.contains(where: { $0.guidInLocalDB == guid }) else { return .invalid }
        self.guid = guid
        fields = PinnedRecordFields(record)
        state.pinStore.submit(.deletePanes(ids: [guid], at: state.pinPlace))
        return .applied
    }

    private func create(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        guard let fields, let url = fields.url, !url.isEmpty else { return .invalid }
        let history = SpaceUndoCenter.shared.ids
        // The Pin facade answers the new Pin's ID at submission.
        let ticket = state.pinStore.submit(.create(PinUnitContent([PinContent(url: url, title: fields.title,
                                                                              icon: fields.icon)]),
                                                   at: state.pinPlace,
                                                   position: .after(state.pinnedAnchorForUndo(anchorGuid, index: index))))
        guard let newGuid = ticket.ids.first else { return .failed }
        history.alias(guid, to: newGuid)
        guid = newGuid
        return .applied
    }
}

extension BrowserState {
    /// Records the steps `body` takes as one Undo entry.
    @discardableResult
    func undoGesture<T>(_ actionName: String, _ body: () -> T) -> T {
        MainActor.assumeIsolated { SpaceUndoCenter.shared.beginGesture(actionName) }
        defer { MainActor.assumeIsolated { SpaceUndoCenter.shared.endGesture() } }
        return body()
    }
}

@MainActor
extension BrowserState {
    /// Whether tab closes in this window go into its Undo history.
    var recordsCloseUndo: Bool {
        !isKioskWindow && !isAgentSpace && !AgentSpaceManager.shared.isAgentOwned(spaceId)
    }

    /// Whether pin, bookmark and move gestures go into its Undo history.
    /// Incognito keeps no pins or bookmarks.
    var recordsSpaceUndo: Bool {
        !isIncognito && recordsCloseUndo
    }

    /// The pinned record to insert after, for one that sat after `anchorGuid`
    /// at `index`: the anchor while it is listed or was just recreated (its
    /// write is queued ahead), otherwise whatever sits at `index` now.
    func pinnedAnchorForUndo(_ anchorGuid: String?, index: Int) -> String? {
        guard let anchorGuid else { return nil }
        let resolved = SpaceUndoCenter.shared.ids.resolve(anchorGuid)
        if resolved != anchorGuid || pinnedTabs.contains(where: { $0.guidInLocalDB == resolved }) {
            return resolved
        }
        let fallback = min(index, pinnedTabs.count)
        return fallback > 0 ? pinnedTabs[fallback - 1].guidInLocalDB : nil
    }

    func recordTabBinding(_ tab: Tab, from: TabBindingUndoCommand.Place, to: TabBindingUndoCommand.Place) {
        guard recordsSpaceUndo, splitGroup(forTabId: tab.guid) == nil else { return }
        SpaceUndoCenter.shared.record(
            TabBindingUndoCommand(tabId: tab.guid, from: from, to: to, spaceId: spaceId), in: self)
    }

    func recordPinnedAddition(guid: String, after anchorGuid: String?) {
        guard recordsSpaceUndo else { return }
        SpaceUndoCenter.shared.record(PinnedPresenceUndoCommand(addedGuid: guid, after: anchorGuid, in: self),
                                      in: self)
    }

    func recordPinnedRemoval(of record: Tab) {
        guard recordsSpaceUndo, record.guidInLocalDB != nil else { return }
        SpaceUndoCenter.shared.record(PinnedPresenceUndoCommand(removing: record, in: self), in: self)
    }
}
