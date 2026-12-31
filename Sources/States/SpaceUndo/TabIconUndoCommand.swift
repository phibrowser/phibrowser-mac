// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Changing the icon of a tab or a pinned tab. Applies only while the icon is
/// still the one this entry left.
@MainActor
final class TabIconUndoCommand: SpaceUndoCommand {
    private let tabId: Int?
    private let pinnedGuid: String?
    private let from: String?
    private let to: String?

    /// A pinned tab is addressed by its record, any other tab by its id.
    init(tabId: Int?, pinnedGuid: String?, from: String?, to: String?) {
        self.tabId = tabId
        self.pinnedGuid = pinnedGuid
        self.from = from
        self.to = to
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.changeTabIcon", value: "Change Icon",
                          comment: "Edit menu - Undo/Redo action name after changing the icon of a tab or pinned tab")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: false, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: true, in: context)
    }

    private func apply(redo: Bool, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState,
              let target = target(in: state),
              state.canChangeIcon(target),
              target.customIcon == (redo ? from : to) else { return .invalid }
        state.applyTabIcon(redo ? to : from, to: target)
        return .applied
    }

    private func target(in state: BrowserState) -> Tab? {
        if let pinnedGuid {
            let guid = SpaceUndoCenter.shared.ids.resolve(pinnedGuid)
            return state.pinnedTabs.first { $0.guidInLocalDB == guid }
        }
        guard let tabId, let id = Int(SpaceUndoCenter.shared.ids.resolve(String(tabId))) else { return nil }
        return state.tabs.first { $0.guid == id }
    }
}

/// Changing a split's icon. Applies only while the icon is still the one this
/// entry left.
@MainActor
final class SplitIconUndoCommand: SpaceUndoCommand {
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
        NSLocalizedString("spaceUndo.action.changeSplitIcon", value: "Change Split Icon",
                          comment: "Edit menu - Undo/Redo action name after changing the icon of a split")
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
              state.canRenameSplit(split.id), split.icon == (redo ? from : to) else { return .invalid }
        state.applySplitIcon(redo ? to : from, to: split.id)
        return .applied
    }
}

@MainActor
extension BrowserState {
    /// `nil` goes back to showing the panes, unless the split has a name.
    func setSplitIcon(_ splitId: String, to icon: String?) {
        guard let group = splitGroup(forId: splitId), canRenameSplit(splitId), group.icon != icon else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                SplitIconUndoCommand(splitId: splitId, paneIds: group.tabIds, from: group.icon, to: icon), in: self)
        }
        applySplitIcon(icon, to: splitId)
    }

    /// Shows the icon right away; Chromium stores it and echoes it back
    /// through `splitVisualsChanged`.
    nonisolated func applySplitIcon(_ icon: String?, to splitId: String) {
        guard let index = splits.firstIndex(where: { $0.id == splitId }) else { return }
        splits[index].icon = icon
        ChromiumLauncher.sharedInstance().bridge?.updateSplitIcon(
            splitId,
            icon: icon ?? "",
            windowId: windowId.int64Value)
    }
}

@MainActor
extension BrowserState {
    /// The record of `tab` when it is a pinned tab or a page of a pinned split.
    private func pinnedIconRecord(for tab: Tab) -> Tab? {
        guard let guid = tab.guidInLocalDB else { return nil }
        return pinnedTabs.first { $0.guidInLocalDB == guid }
    }

    func canChangeIcon(_ tab: Tab) -> Bool {
        pinnedIconRecord(for: tab) != nil || canRenameTitle(tab)
    }

    /// The icon `tab` shows: a pinned tab's comes from its record.
    func customIcon(of tab: Tab) -> String? {
        (pinnedIconRecord(for: tab) ?? tab).customIcon
    }

    /// `nil` goes back to the favicon.
    func setTabIcon(_ tab: Tab, to icon: String?) {
        // Comfortable lists the open tab of a bookmark, which shows the bookmark's icon.
        if let guid = tab.guidInLocalDB, let bookmark = bookmarkManager.bookmark(withGuid: guid) {
            bookmarkManager.updateIcons(guid: bookmark.guid, to: BookmarkIcons(panes: [icon]))
            return
        }
        let record = pinnedIconRecord(for: tab)
        guard record != nil || canRenameTitle(tab) else { return }
        let target = record ?? tab
        guard target.customIcon != icon else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                TabIconUndoCommand(tabId: record == nil ? tab.guid : nil, pinnedGuid: record?.guidInLocalDB,
                                   from: target.customIcon, to: icon),
                in: self)
        }
        applyTabIcon(icon, to: target)
    }

    /// A pinned record saves the icon and hands it to its open tab.
    func applyTabIcon(_ icon: String?, to target: Tab) {
        guard let guid = target.guidInLocalDB,
              let record = pinnedTabs.first(where: { $0.guidInLocalDB == guid }) else {
            target.customIcon = icon
            return
        }
        // Through the Pin facade (the integration branch's Pin family is in the
        // data core; the icon is device-local data of the core, ABI 1.37).
        pinStore.submit(.setIcon(id: guid, at: pinPlace, icon: icon ?? "default"))
        record.customIcon = icon
        for tab in tabs where tab.guidInLocalDB == guid {
            tab.customIcon = icon
        }
    }
}

/// Changing the icon of a whole pinned split. Applies only while the icon is
/// still the one this entry left.
@MainActor
final class PinnedSplitIconUndoCommand: SpaceUndoCommand {
    private let pinnedGuid: String
    private let from: String?
    private let to: String?

    /// The split is addressed by one of its records.
    init(pinnedGuid: String, from: String?, to: String?) {
        self.pinnedGuid = pinnedGuid
        self.from = from
        self.to = to
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.changeSplitIcon", value: "Change Split Icon",
                          comment: "Edit menu - Undo/Redo action name after changing the icon of a split")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: false, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: true, in: context)
    }

    private func apply(redo: Bool, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let guid = SpaceUndoCenter.shared.ids.resolve(pinnedGuid)
        guard let record = state.pinnedTabs.first(where: { $0.guidInLocalDB == guid }),
              let dbGuids = state.pinnedSplitDBGuids(forPinnedTab: record),
              state.pinnedSplitIcon(dbGuids: dbGuids) == (redo ? from : to) else { return .invalid }
        state.applyPinnedSplitIcon(redo ? to : from, dbGuids: dbGuids)
        return .applied
    }
}

@MainActor
extension BrowserState {
    /// `nil` goes back to showing the pages.
    func setPinnedSplitIcon(dbGuids: [String], to icon: String?) {
        let oldIcon = pinnedSplitIcon(dbGuids: dbGuids)
        guard let first = dbGuids.first, oldIcon != icon else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                PinnedSplitIconUndoCommand(pinnedGuid: first, from: oldIcon, to: icon), in: self)
        }
        applyPinnedSplitIcon(icon, dbGuids: dbGuids)
    }

    func applyPinnedSplitIcon(_ icon: String?, dbGuids: [String]) {
        guard let first = dbGuids.first else { return }
        pinStore.submit(.setSplitIcon(id: first, at: pinPlace, icon: icon))
        for record in pinnedTabs where record.guidInLocalDB.map(dbGuids.contains) == true {
            record.pinnedSplitIcon = icon
        }
        let openTabIds = tabs.filter { $0.guidInLocalDB.map(dbGuids.contains) == true }.map(\.guid)
        if let group = splits.first(where: { $0.isPinned && $0.tabIds.contains(where: openTabIds.contains) }) {
            applySplitIcon(icon, to: group.id)
        }
    }
}

@MainActor
extension BrowserState {
    private static let resetNameAndIconActionName = NSLocalizedString(
        "spaceUndo.action.resetNameAndIcon", value: "Reset Name and Icon",
        comment: "Edit menu - Undo/Redo action name after dropping the name and icon given to a tab or split")

    /// One Undo step for both.
    func resetNameAndIcon(of tab: Tab) {
        guard canRenameTitle(tab) else { return }
        undoGesture(Self.resetNameAndIconActionName) {
            renameTab(tab, to: "")
            setTabIcon(tab, to: nil)
        }
    }

    func resetSplitNameAndIcon(_ splitId: String) {
        guard canRenameSplit(splitId) else { return }
        undoGesture(Self.resetNameAndIconActionName) {
            renameSplit(splitId, to: "")
            setSplitIcon(splitId, to: nil)
        }
    }
}
