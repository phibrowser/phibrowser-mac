// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Naming an ordinary tab, or clearing its name. A name is nil while the tab
/// shows its page title.
@MainActor
final class TabRenameUndoCommand: SpaceUndoCommand {
    private let tabId: Int
    private let from: String?
    private let to: String?

    init(tabId: Int, from: String?, to: String?) {
        self.tabId = tabId
        self.from = from
        self.to = to
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.renameTab", value: "Rename Tab", comment: "Edit menu - Undo/Redo action name after renaming a tab")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: false, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: true, in: context)
    }

    /// Applies only while the tab still has the name this entry left, so a
    /// rename made since is not overwritten.
    private func apply(redo: Bool, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let id = Int(SpaceUndoCenter.shared.ids.resolve(String(tabId))) ?? tabId
        guard let tab = state.tabs.first(where: { $0.guid == id }), state.canRenameTitle(tab),
              tab.customTitle == (redo ? from : to) else { return .invalid }
        tab.rename(to: (redo ? to : from) ?? "")
        return .applied
    }
}

/// Naming a split, or clearing its name. Found by its id, or by a pane after
/// Chromium recreated it under a new id.
@MainActor
final class SplitRenameUndoCommand: SpaceUndoCommand {
    private let splitId: String
    private let paneIds: [Int]
    private let from: String?
    private let to: String?

    init(splitId: String, paneIds: [Int], from: String?, to: String?) {
        self.splitId = splitId
        self.paneIds = paneIds
        self.from = from
        self.to = to
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.renameSplit", value: "Rename Split", comment: "Edit menu - Undo/Redo action name after renaming a split")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: false, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: true, in: context)
    }

    private func apply(redo: Bool, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        guard let split = state.splitForUndo(splitId: splitId, paneIds: paneIds),
              state.canRenameSplit(split.id), split.title == (redo ? from : to) else { return .invalid }
        state.applySplitTitle(redo ? to : from, to: split.id)
        return .applied
    }
}

@MainActor
extension BrowserState {
    /// The split an undo entry was made for: by id, else the one holding
    /// exactly its panes, since Chromium can rebuild a split under a new id.
    func splitForUndo(splitId: String, paneIds: [Int]) -> SplitGroup? {
        if let split = splitGroup(forId: splitId) { return split }
        let ids = SpaceUndoCenter.shared.ids
        let panes = paneIds.map { Int(ids.resolve(String($0))) ?? $0 }
        guard let first = panes.first, let split = splitGroup(forTabId: first),
              split.paneCount == panes.count,
              panes.allSatisfy({ split.contains(tabId: $0) }) else { return nil }
        return split
    }

    /// Names `tab` from its name field; an empty name goes back to the page
    /// title.
    func renameTab(_ tab: Tab, to newTitle: String) {
        let title = SplitGroup.nonEmpty(String(newTitle.prefix(SplitGroup.maxNameLength)))
        guard title != tab.customTitle else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                TabRenameUndoCommand(tabId: tab.guid, from: tab.customTitle, to: title), in: self)
        }
        tab.rename(to: title ?? "")
    }

    /// Names the split; an empty name clears it.
    func renameSplit(_ splitId: String, to rawTitle: String) {
        guard let group = splitGroup(forId: splitId) else { return }
        let title = SplitGroup.nonEmpty(String(rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(SplitGroup.maxNameLength)))
        guard title != group.title else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                SplitRenameUndoCommand(splitId: splitId, paneIds: group.tabIds, from: group.title, to: title), in: self)
        }
        applySplitTitle(title, to: splitId)
    }

    /// Shows the name right away; Chromium stores it and echoes it back
    /// through `splitVisualsChanged`.
    func applySplitTitle(_ title: String?, to splitId: String) {
        guard let index = splits.firstIndex(where: { $0.id == splitId }) else { return }
        splits[index].title = title
        ChromiumLauncher.sharedInstance().bridge?.updateSplitTitle(
            splitId,
            title: title ?? "",
            windowId: windowId.int64Value)
    }
}

extension Tab {
    /// The name the user gave this tab, nil while it shows its page title.
    var customTitle: String? {
        guard let storedTitle, !storedTitle.isEmpty else { return nil }
        return storedTitle
    }
}
