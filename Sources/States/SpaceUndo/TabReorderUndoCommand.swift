// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// Reordering tabs in the tab list. Each tab goes back after the tab it
/// followed; tabs closed since are skipped. Tabs in a split or a tab group
/// are not recorded.
@MainActor
final class TabReorderUndoCommand: SpaceUndoCommand {
    private let tabIds: [Int]
    private let before: [Int]
    private let after: [Int]

    init(tabIds: [Int], before: [Int], after: [Int]) {
        self.tabIds = tabIds
        self.before = before
        self.after = after
    }

    var actionName: String {
        tabIds.count == 1
            ? NSLocalizedString("spaceUndo.action.moveTab", value: "Move Tab", comment: "Edit menu - Undo/Redo action name after dragging a tab to another place in the tab list")
            : NSLocalizedString("spaceUndo.action.moveTabs", value: "Move Tabs", comment: "Edit menu - Undo/Redo action name after dragging several tabs to another place in the tab list")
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
        let resolve = { (id: Int) in Int(ids.resolve(String(id))) ?? id }
        let moving = order.filter(tabIds.contains).map(resolve)
        let target = order.map(resolve)
        guard moving.allSatisfy(state.isReorderableForUndo) else { return .invalid }

        // Each moving tab goes after the closest tab before it in `target`
        // that is still in the list; the moves run in `target` order.
        var current = state.normalTabIdsForUndo
        var steps: [(id: Int, to: Int)] = []
        let movingSet = Set(moving)
        for id in moving {
            guard let index = target.firstIndex(of: id) else { continue }
            let anchor = target[..<index].last { movingSet.contains($0) || current.contains($0) }
            let to = anchor.flatMap { current.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            guard let from = current.firstIndex(of: id) else { return .invalid }
            steps.append((id, to))
            current.remove(at: from)
            current.insert(id, at: from < to ? to - 1 : to)
        }
        guard moving.allSatisfy({ !state.splitsOrGroupsAround($0, in: current) }) else { return .invalid }

        for step in steps {
            guard let from = state.normalTabIdsForUndo.firstIndex(of: step.id) else { return .invalid }
            state.moveNormalTabLocally(from: from, to: step.to)
        }
        return .applied
    }
}

/// The tab list order before a drag, for recording it once the drag is done.
struct TabReorderSnapshot {
    let tabIds: [Int]
    let order: [Int]
}

@MainActor
extension BrowserState {
    /// Tab list ids in the order the reorder calls index.
    var normalTabIdsForUndo: [Int] { normalTabs.map(\.guid) }

    /// Whether a tab's reorder can be undone: a tab of the tab list that
    /// is not in a split or a tab group.
    func isReorderableForUndo(_ tabId: Int) -> Bool {
        guard normalTabIdsForUndo.contains(tabId),
              let tab = tabs.first(where: { $0.guid == tabId }) else { return false }
        return !tab.isPinned && tab.groupToken == nil && splitGroup(forTabId: tabId) == nil
    }

    /// True when `tabId` would sit between two tabs of one split or one
    /// tab group in `order`.
    fileprivate func splitsOrGroupsAround(_ tabId: Int, in order: [Int]) -> Bool {
        guard let index = order.firstIndex(of: tabId), index > 0, index + 1 < order.count else { return false }
        let left = order[index - 1], right = order[index + 1]
        if let split = splitGroup(forTabId: left), split.tabIds.contains(right) { return true }
        let token = { (id: Int) in self.tabs.first { $0.guid == id }?.groupToken }
        return token(left) != nil && token(left) == token(right)
    }

    /// Call before a drag reorders `tabIds`; nil when it is not undoable.
    func tabReorderSnapshot(_ tabIds: [Int]) -> TabReorderSnapshot? {
        guard recordsSpaceUndo, !tabIds.isEmpty, tabIds.allSatisfy(isReorderableForUndo) else { return nil }
        return TabReorderSnapshot(tabIds: tabIds, order: normalTabIdsForUndo)
    }

    /// Records the reorder since `snapshot`, once the drag has also settled
    /// any tab group change. A drag that joined or left a group is skipped.
    func recordTabReorder(since snapshot: TabReorderSnapshot?) {
        guard let snapshot, normalTabIdsForUndo != snapshot.order,
              snapshot.tabIds.allSatisfy(isReorderableForUndo) else { return }
        SpaceUndoCenter.shared.record(
            TabReorderUndoCommand(tabIds: snapshot.tabIds, before: snapshot.order, after: normalTabIdsForUndo),
            in: self)
    }
}
