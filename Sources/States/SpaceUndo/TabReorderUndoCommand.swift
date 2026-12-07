// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// The tab list order and the groups of the tabs a gesture moved.
struct TabArrangement: Equatable {
    let order: [Int]
    /// The group token of each moved tab that is in a group.
    let groups: [Int: String]
}

/// Moving tabs in the tab list, including into, out of and between tab
/// groups. Each tab goes back after the tab it followed and into the group
/// it was in; a group that has closed since comes back with its title and
/// color. Tabs closed since are skipped. A split moves as one unit.
@MainActor
final class TabReorderUndoCommand: SpaceUndoCommand {
    let actionName: String
    private let tabIds: [Int]
    private let before: TabArrangement
    private let after: TabArrangement
    /// Title and color of the groups in either arrangement, by recorded token.
    private var looks: [String: TabGroupLook]

    init(actionName: String? = nil, tabIds: [Int], before: TabArrangement, after: TabArrangement,
         looks: [String: TabGroupLook]) {
        self.actionName = actionName ?? (tabIds.count == 1
            ? NSLocalizedString("spaceUndo.action.moveTab", value: "Move Tab", comment: "Edit menu - Undo/Redo action name after dragging a tab to another place in the tab list")
            : NSLocalizedString("spaceUndo.action.moveTabs", value: "Move Tabs", comment: "Edit menu - Undo/Redo action name after dragging several tabs to another place in the tab list"))
        self.tabIds = tabIds
        self.before = before
        self.after = after
        self.looks = looks
    }

    static var moveSplitName: String {
        NSLocalizedString("spaceUndo.action.moveSplit", value: "Move Split", comment: "Edit menu - Undo/Redo action name after dragging a split to another place in the tab list")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        restore(before, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        restore(after, in: context)
    }

    private func restore(_ arrangement: TabArrangement, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let ids = SpaceUndoCenter.shared.ids
        let resolve = { (id: Int) in Int(ids.resolve(String(id))) ?? id }
        let moving = arrangement.order.filter(tabIds.contains).map(resolve)
        let target = arrangement.order.map(resolve)
        guard moving.allSatisfy(state.isReorderableForUndo) else { return .invalid }
        rememberLooks(in: state)

        var wanted: [Int: String] = [:]
        for (id, token) in arrangement.groups { wanted[resolve(id)] = token }
        let movingSet = Set(moving)
        let groupOnceRestored = { (id: Int) -> String? in
            movingSet.contains(id) ? wanted[id].map(ids.resolve) : state.groupToken(ofTab: id)
        }

        // A split moves as one unit, and only when all of it moves.
        var units: [[Int]] = []
        for id in moving where !units.contains(where: { $0.contains(id) }) {
            guard let split = state.splitGroup(forTabId: id) else {
                units.append([id])
                continue
            }
            guard split.tabIds.allSatisfy(movingSet.contains) else { return .invalid }
            units.append(split.tabIds)
        }

        // Each unit goes after the closest tab before it in `target` that is
        // still in the list; the moves run in `target` order.
        var current = state.normalTabIdsForUndo
        var steps: [(lead: Int, to: Int)] = []
        for unit in units {
            guard let index = unit.compactMap({ target.firstIndex(of: $0) }).min() else { continue }
            let anchor = target[..<index].last { !unit.contains($0) && (movingSet.contains($0) || current.contains($0)) }
            let to = anchor.flatMap { current.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            guard let from = unit.compactMap({ current.firstIndex(of: $0) }).min() else { return .invalid }
            steps.append((current[from], to))
            current.removeAll(where: unit.contains)
            current.insert(contentsOf: unit, at: from < to ? to - unit.count : to)
        }
        guard !units.contains(where: { state.landsInsideAnother($0, in: current, groupOf: groupOnceRestored) }) else {
            return .invalid
        }

        let regrouping = moving.filter { state.groupToken(ofTab: $0) != groupOnceRestored($0) }
        for step in steps {
            guard let from = state.normalTabIdsForUndo.firstIndex(of: step.lead) else { return .invalid }
            state.moveNormalTabLocally(from: from, to: step.to, syncChromiumOrder: regrouping.isEmpty)
        }
        if !regrouping.isEmpty {
            regroup(regrouping, into: wanted, in: state)
            state.syncNormalTabsRelativeOrderToChromium(tabIds: moving)
        }
        return .applied
    }

    /// Same steps as a drag that changes groups: leave, join or recreate,
    /// then mirror the membership locally before Chromium echoes it.
    private func regroup(_ tabIds: [Int], into wanted: [Int: String], in state: BrowserState) {
        let ids = SpaceUndoCenter.shared.ids
        let bridge = state.tabGroupBridge
        let leaving = tabIds.filter { state.groupToken(ofTab: $0) != nil }
        if !leaving.isEmpty {
            bridge.removeTabsFromGroups(leaving, windowId: state.windowId)
        }
        var updates: [(tabId: Int, newToken: String?)] = tabIds.filter { wanted[$0] == nil }.map { ($0, nil) }
        var joining: [String: [Int]] = [:]
        for id in tabIds {
            if let token = wanted[id] { joining[token, default: []].append(id) }
        }
        for (recorded, members) in joining {
            var token = ids.resolve(recorded)
            if state.groups[token] != nil {
                bridge.addTabs(members, toGroup: token, windowId: state.windowId)
            } else {
                let look = looks[recorded]
                guard let created = bridge.createGroup(tabIds: members, title: look?.title,
                                                       color: look?.color, windowId: state.windowId) else {
                    AppLogWarn("[SpaceUndo] Could not recreate tab group for tabs \(members)")
                    continue
                }
                ids.alias(token, to: created)
                token = created
            }
            updates += members.map { ($0, token) }
        }
        state.applyOptimisticGroupMembership(updates: updates)
    }

    /// A group created by the gesture gets its look once Chromium reports it,
    /// so the look is refreshed before every undo and redo.
    private func rememberLooks(in state: BrowserState) {
        looks.merge(state.groupLooks(Set(before.groups.values).union(after.groups.values))) { $1 }
    }
}

/// The tab list before a drag or group change, for recording it once done.
struct TabReorderSnapshot {
    let tabIds: [Int]
    let arrangement: TabArrangement
    let looks: [String: TabGroupLook]
}

@MainActor
extension BrowserState {
    /// Tab list ids in the order the reorder calls index.
    var normalTabIdsForUndo: [Int] { normalTabs.map(\.guid) }

    /// Whether a tab's move can be undone: a tab of the tab list.
    func isReorderableForUndo(_ tabId: Int) -> Bool {
        guard normalTabIdsForUndo.contains(tabId),
              let tab = tabs.first(where: { $0.guid == tabId }) else { return false }
        return !tab.isPinned
    }

    /// True when `unit` (one tab, or the panes of a split) would sit between
    /// two tabs of one split, or of a tab group it is not in, in `order`.
    fileprivate func landsInsideAnother(_ unit: [Int], in order: [Int], groupOf: (Int) -> String?) -> Bool {
        let indices = unit.compactMap { order.firstIndex(of: $0) }
        guard let first = indices.min(), let last = indices.max(), first > 0, last + 1 < order.count else {
            return false
        }
        let left = order[first - 1], right = order[last + 1]
        if let split = splitGroup(forTabId: left), split.tabIds.contains(right) { return true }
        guard let token = groupOf(left), token == groupOf(right) else { return false }
        return groupOf(unit[0]) != token
    }

    /// `tabIds` with the other panes of any split among them.
    private func withSplitPanes(_ tabIds: [Int]) -> [Int] {
        var result: [Int] = []
        for id in tabIds {
            for pane in splitGroup(forTabId: id)?.tabIds ?? [id] where !result.contains(pane) {
                result.append(pane)
            }
        }
        return result
    }

    func groupLooks(_ tokens: Set<String>) -> [String: TabGroupLook] {
        let ids = SpaceUndoCenter.shared.ids
        var looks: [String: TabGroupLook] = [:]
        for token in tokens {
            if let group = groups[ids.resolve(token)] { looks[token] = TabGroupLook(group) }
        }
        return looks
    }

    private func tabArrangement(_ tabIds: [Int]) -> TabArrangement {
        let groups = tabIds.compactMap { id in groupToken(ofTab: id).map { (id, $0) } }
        return TabArrangement(order: normalTabIdsForUndo,
                              groups: Dictionary(groups, uniquingKeysWith: { first, _ in first }))
    }

    /// Call before a drag or group change moves `tabIds`; nil when it is not undoable.
    func tabReorderSnapshot(_ tabIds: [Int]) -> TabReorderSnapshot? {
        let tabIds = withSplitPanes(tabIds)
        guard recordsSpaceUndo, !tabIds.isEmpty, tabIds.allSatisfy(isReorderableForUndo) else { return nil }
        let arrangement = tabArrangement(tabIds)
        return TabReorderSnapshot(tabIds: tabIds, arrangement: arrangement,
                                  looks: groupLooks(Set(arrangement.groups.values)))
    }

    /// Records what changed since `snapshot`, once the change has also set
    /// the tabs' groups locally.
    func recordTabReorder(since snapshot: TabReorderSnapshot?, actionName: String? = nil) {
        guard let snapshot, snapshot.tabIds.allSatisfy(isReorderableForUndo) else { return }
        let after = tabArrangement(snapshot.tabIds)
        guard after != snapshot.arrangement else { return }
        let looks = snapshot.looks.merging(groupLooks(Set(after.groups.values))) { old, _ in old }
        let isOneSplit = snapshot.tabIds.count > 1
            && splitGroup(forTabId: snapshot.tabIds[0]).map { Set($0.tabIds) == Set(snapshot.tabIds) } == true
        SpaceUndoCenter.shared.record(
            TabReorderUndoCommand(actionName: actionName ?? (isOneSplit ? TabReorderUndoCommand.moveSplitName : nil),
                                  tabIds: snapshot.tabIds,
                                  before: snapshot.arrangement, after: after, looks: looks),
            in: self)
    }
}
