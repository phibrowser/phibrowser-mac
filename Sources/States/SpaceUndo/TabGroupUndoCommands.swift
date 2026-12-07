// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// A tab group's title and color, to recreate a group that closed.
struct TabGroupLook {
    let title: String
    let color: GroupColor

    init(_ group: WebContentGroupInfo) {
        title = group.title
        color = group.color
    }
}

enum TabGroupActionName {
    static var groupTabs: String {
        NSLocalizedString("spaceUndo.action.groupTabs", value: "Group Tabs", comment: "Edit menu - Undo/Redo action name after putting tabs in a new tab group")
    }
    static var addToGroup: String {
        NSLocalizedString("spaceUndo.action.addToGroup", value: "Add to Group", comment: "Edit menu - Undo/Redo action name after adding tabs to an existing tab group")
    }
    static var removeFromGroup: String {
        NSLocalizedString("spaceUndo.action.removeFromGroup", value: "Remove from Group", comment: "Edit menu - Undo/Redo action name after taking a tab out of its tab group")
    }
    static var ungroup: String {
        NSLocalizedString("spaceUndo.action.ungroup", value: "Ungroup Tabs", comment: "Edit menu - Undo/Redo action name after ungrouping a tab group")
    }
}

/// Renaming a tab group or changing its color.
@MainActor
final class TabGroupEditUndoCommand: SpaceUndoCommand {
    enum Change {
        case title(from: String, to: String)
        case color(from: GroupColor, to: GroupColor)
    }

    private let token: String
    private let change: Change

    init(token: String, change: Change) {
        self.token = token
        self.change = change
    }

    var actionName: String {
        switch change {
        case .title:
            NSLocalizedString("spaceUndo.action.renameGroup", value: "Rename Group", comment: "Edit menu - Undo/Redo action name after renaming a tab group")
        case .color:
            NSLocalizedString("spaceUndo.action.changeGroupColor", value: "Change Group Color", comment: "Edit menu - Undo/Redo action name after changing a tab group's color")
        }
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: false, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(redo: true, in: context)
    }

    /// Applies only while the group still shows the value this entry left,
    /// so an edit made since is not overwritten.
    private func apply(redo: Bool, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        guard let group = state.groups[SpaceUndoCenter.shared.ids.resolve(token)] else { return .invalid }
        switch change {
        case let .title(from, to):
            guard group.title == (redo ? from : to) else { return .invalid }
            state.applyGroupTitle(redo ? to : from, to: group)
        case let .color(from, to):
            guard group.color == (redo ? from : to) else { return .invalid }
            state.applyGroupColor(redo ? to : from, to: group)
        }
        return .applied
    }
}

/// Dragging a whole tab group to another place in the tab list. The group
/// goes back after the tab it followed.
@MainActor
final class TabGroupMoveUndoCommand: SpaceUndoCommand {
    private let token: String
    private let before: [Int]
    private let after: [Int]

    init(token: String, before: [Int], after: [Int]) {
        self.token = token
        self.before = before
        self.after = after
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.moveGroup", value: "Move Group", comment: "Edit menu - Undo/Redo action name after dragging a tab group to another place in the tab list")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        restore(before, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        restore(after, in: context)
    }

    private func restore(_ order: [Int], in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let ids = SpaceUndoCenter.shared.ids
        let token = ids.resolve(token)
        let current = state.normalTabIdsForUndo
        let members = current.filter { state.groupToken(ofTab: $0) == token }
        guard let first = members.first, let start = current.firstIndex(of: first),
              Array(current[start..<(start + members.count)]) == members else { return .invalid }

        let memberSet = Set(members)
        let target = order.map { Int(ids.resolve(String($0))) ?? $0 }
        guard let firstInTarget = target.firstIndex(where: memberSet.contains) else { return .invalid }
        let rest = current.filter { !memberSet.contains($0) }
        let anchor = target[..<firstInTarget].last(where: rest.contains)
        let anchorIndex = anchor.flatMap { rest.firstIndex(of: $0) }
        let left = anchorIndex.map { rest[$0] }
        let rightIndex = anchorIndex.map { $0 + 1 } ?? 0
        let right = rightIndex < rest.count ? rest[rightIndex] : nil
        if let left, let right, state.splitsOrGroupsBetween(left, right) { return .invalid }

        let to = anchor.flatMap { current.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        state.moveNormalTabSlice(memberIds: members, to: to)
        return .applied
    }
}

@MainActor
extension BrowserState {
    func groupToken(ofTab tabId: Int) -> String? {
        tabs.first { $0.guid == tabId }?.groupToken
    }

    /// True when `left` and `right` are two tabs of one split or one tab group.
    func splitsOrGroupsBetween(_ left: Int, _ right: Int) -> Bool {
        if let split = splitGroup(forTabId: left), split.tabIds.contains(right) { return true }
        guard let token = groupToken(ofTab: left) else { return false }
        return token == groupToken(ofTab: right)
    }

    func renameGroup(_ token: String, to title: String) {
        guard let group = groups[token], group.title != title else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                TabGroupEditUndoCommand(token: token, change: .title(from: group.title, to: title)), in: self)
        }
        applyGroupTitle(title, to: group)
    }

    func setGroupColor(_ token: String, to color: GroupColor) {
        guard let group = groups[token], group.color != color else { return }
        if recordsSpaceUndo {
            SpaceUndoCenter.shared.record(
                TabGroupEditUndoCommand(token: token, change: .color(from: group.color, to: color)), in: self)
        }
        applyGroupColor(color, to: group)
    }

    /// Shows the new title before Chromium echoes it back, so an Undo right
    /// after the edit sees it.
    fileprivate func applyGroupTitle(_ title: String, to group: WebContentGroupInfo) {
        group.title = title
        tabGroupBridge.setTitle(title, ofGroup: group.token, windowId: windowId)
    }

    fileprivate func applyGroupColor(_ color: GroupColor, to group: WebContentGroupInfo) {
        group.color = color
        tabGroupBridge.setColor(color, ofGroup: group.token, windowId: windowId)
    }

    /// Records a drag of the whole group `memberIds` from `before`.
    func recordTabGroupMove(_ memberIds: [Int], before: [Int]) {
        guard recordsSpaceUndo, before != normalTabIdsForUndo,
              let token = memberIds.first.flatMap(groupToken(ofTab:)),
              Set(memberIds) == Set(normalTabIdsForUndo.filter { groupToken(ofTab: $0) == token }) else { return }
        SpaceUndoCenter.shared.record(
            TabGroupMoveUndoCommand(token: token, before: before, after: normalTabIdsForUndo), in: self)
    }
}
